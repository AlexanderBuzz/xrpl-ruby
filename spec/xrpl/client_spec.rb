# frozen_string_literal: true

require_relative '../../lib/xrpl/client'

describe XRPL::Client do
  let(:client) { described_class.new('wss://example.com') }

  describe '#request' do
    let(:connection) { instance_double(Faye::WebSocket::Client) }

    it 'returns request id and sends command payload' do
      sent_json = nil
      allow(connection).to receive(:send) { |payload| sent_json = JSON.parse(payload) }

      client.instance_variable_set(:@connection, connection)
      id = client.request('ping')

      expect(id).to be_a(String)
      expect(id).not_to be_empty
      expect(sent_json['id']).to eq(id)
      expect(sent_json['command']).to eq('ping')
    end

    it 'merges params into request payload' do
      sent_json = nil
      allow(connection).to receive(:send) { |payload| sent_json = JSON.parse(payload) }

      client.instance_variable_set(:@connection, connection)
      client.request('ledger', ledger_index: 'validated')

      expect(sent_json['command']).to eq('ledger')
      expect(sent_json['ledger_index']).to eq('validated')
      expect(sent_json['id']).to be_a(String)
    end

    it 'raises when not connected' do
      expect { client.request('ping') }.to raise_error(RuntimeError, 'Not connected')
    end

    it 'registers pending request keyed by generated id' do
      allow(connection).to receive(:send)

      client.instance_variable_set(:@connection, connection)
      id = client.request('ping')

      requests = client.instance_variable_get(:@requests)
      expect(requests[id]).to eq(:pending)
    end
  end

  describe '#request_with_retry' do
    it 'retries transient failures and succeeds within max attempts' do
      attempts = 0
      allow(client).to receive(:request_with_response) do
        attempts += 1
        raise RuntimeError, 'temporary transport failure' if attempts < 3

        { 'id' => 'ok', 'result' => { 'status' => 'success' } }
      end

      response = client.request_with_retry('account_info', { account: 'rAccount' }, max_attempts: 3)

      expect(response.dig('result', 'status')).to eq('success')
      expect(attempts).to eq(3)
    end

    it 'raises deterministic terminal failure after max attempts' do
      allow(client).to receive(:request_with_response).and_raise(RuntimeError, 'temporary transport failure')

      expect do
        client.request_with_retry('account_info', { account: 'rAccount' }, max_attempts: 2)
      end.to raise_error(RuntimeError, 'temporary transport failure')

      expect(client).to have_received(:request_with_response).exactly(2).times
    end
  end

  describe '#account_tx_all' do
    it 'continues pagination while marker exists and stops when marker is absent' do
      first_page = {
        'result' => {
          'transactions' => [{ 'hash' => 'A' }],
          'marker' => 'next-page-marker'
        }
      }
      second_page = {
        'result' => {
          'transactions' => [{ 'hash' => 'B' }]
        }
      }

      expect(client).to receive(:request_with_retry)
        .with('account_tx', hash_including(account: 'rAccount', limit: 2), max_attempts: 3, timeout: 10)
        .and_return(first_page)
      expect(client).to receive(:request_with_retry)
        .with('account_tx', hash_including(account: 'rAccount', limit: 2, marker: 'next-page-marker'), max_attempts: 3, timeout: 10)
        .and_return(second_page)

      responses = client.account_tx_all(account: 'rAccount', limit: 2)

      expect(responses).to eq([first_page, second_page])
    end

    it 'stops pagination when explicit page_limit is reached' do
      first_page = { 'result' => { 'transactions' => [{ 'hash' => 'A' }], 'marker' => 'm1' } }
      expect(client).to receive(:request_with_retry).once.and_return(first_page)

      responses = client.account_tx_all(account: 'rAccount', limit: 2, page_limit: 1)

      expect(responses).to eq([first_page])
    end

    # account_tx reads a range of ledgers; a ledger_index on the next page
    # would narrow it to one.
    # account_tx reports ledger_index_min and ledger_index_max and pages with
    # an object marker (rippled AccountTx.cpp).
    it 'does not pin the pages to one ledger' do
      sent = []
      marker = { 'ledger' => 95_000, 'seq' => 4 }
      # A ledger_hash here would pin any command that is not a range command.
      pages = [{ 'result' => { 'marker' => marker, 'ledger_index_min' => 32_570, 'ledger_index_max' => 95_116,
                               'ledger_hash' => 'AB' * 32, 'transactions' => [] } },
               { 'result' => { 'ledger_index_min' => 32_570, 'ledger_index_max' => 95_116, 'transactions' => [] } }]
      allow(client).to receive(:request_with_retry) { |_, params, **| sent << params; pages.shift }

      client.account_tx_all(account: 'rAccount', ledger_index_min: -1, ledger_index_max: -1)

      expect(sent.last).to eq(account: 'rAccount', ledger_index_min: -1, ledger_index_max: -1, marker: marker)
    end
  end

  # A paged read of one ledger's state has to stay on one ledger version;
  # repeating 'validated' could mix two.
  describe '#request_all' do
    def serve(*results)
      sent = []
      responses = results.map { |result| { 'result' => result, 'status' => 'success' } }
      allow(client).to receive(:request_with_retry) do |command, params, **options|
        sent << [command, params, options]
        responses.shift
      end
      sent
    end

    # A closed ledger is reported with its hash and index
    # (RPC::injectLedgerFields); the hash names that ledger even where
    # another one at the same index is validated later.
    it 'reads every page after the first from the closed ledger the first one reports, by its hash' do
      closed = { 'ledger_hash' => 'AB' * 32, 'ledger_index' => 100, 'validated' => true }
      sent = serve(closed.merge('lines' => [1], 'marker' => 'm1'),
                   closed.merge('lines' => [2], 'marker' => 'm2'),
                   closed.merge('lines' => [3]))

      pages = client.request_all('account_lines', account: 'rAccount', ledger_index: 'validated')

      expect(pages.map { |page| page['result']['lines'] }).to eq([[1], [2], [3]])
      expect(sent.map { |_, params, _| params }).to eq([
        { account: 'rAccount', ledger_index: 'validated' },
        { account: 'rAccount', ledger_hash: 'AB' * 32, marker: 'm1' },
        { account: 'rAccount', ledger_hash: 'AB' * 32, marker: 'm2' }
      ])
      expect(sent.map(&:first).uniq).to eq(['account_lines'])
      expect(sent.first.last).to eq(max_attempts: 3, timeout: 10)
    end

    it 'keeps a ledger_hash as it is' do
      sent = serve({ 'marker' => 'm1', 'ledger_index' => 100 }, {})

      client.request_all('account_objects', account: 'rAccount', ledger_hash: 'AB' * 32)

      expect(sent.last[1]).to eq(account: 'rAccount', ledger_hash: 'AB' * 32, marker: 'm1')
    end

    it 'stays on the open ledger, which is reported by ledger_current_index' do
      sent = serve({ 'marker' => 'm1', 'ledger_current_index' => 105 }, {})

      client.request_all('account_lines', account: 'rAccount', ledger_index: 'current')

      expect(sent.last[1]).to eq(account: 'rAccount', ledger_index: 'current', marker: 'm1')
    end

    # ledger_data adds ledger_hash and ledger_index even for the open ledger
    # (LedgerData.cpp).
    it 'stays on the open ledger with ledger_data, which reports a hash as well' do
      sent = serve({ 'marker' => 'm1', 'ledger_current_index' => 105, 'ledger_hash' => 'CD' * 32,
                     'ledger_index' => 105, 'state' => [] }, {})

      client.request_all('ledger_data', ledger_index: 'current')

      expect(sent.last[1]).to eq(ledger_index: 'current', marker: 'm1')
    end

    it 'reads string keys and replaces the legacy ledger selector' do
      sent = serve({ 'marker' => 'm1', 'ledger_hash' => 'AB' * 32, 'ledger_index' => 100 }, {})

      client.request_all('account_lines', **{ 'account' => 'rAccount', 'ledger' => 'validated' })

      expect(sent.last[1]).to eq(account: 'rAccount', ledger_hash: 'AB' * 32, marker: 'm1')
    end

    it 'keeps a ledger_hash given with a string key' do
      sent = serve({ 'marker' => 'm1', 'ledger_hash' => 'AB' * 32, 'ledger_index' => 100 }, {})

      client.request_all('account_objects', **{ 'account' => 'rAccount', 'ledger_hash' => 'EF' * 32 })

      expect(sent.last[1]).to eq(account: 'rAccount', ledger_hash: 'EF' * 32, marker: 'm1')
    end

    it 'stops at the last page, at page_limit and at an error' do
      serve({ 'marker' => 'm1', 'ledger_index' => 100 }, { 'marker' => 'm2', 'ledger_index' => 100 }, {})
      expect(client.request_all('ledger_data', page_limit: 2).size).to eq(2)

      allow(client).to receive(:request_with_retry)
        .and_return({ 'status' => 'error', 'error' => 'actNotFound' })
      expect(client.request_all('account_lines', account: 'rNobody').size).to eq(1)
    end

    it 'takes nil for max_attempts or timeout as the default' do
      sent = serve({})

      client.account_tx_all(account: 'rAccount', max_attempts: nil, timeout: nil)

      expect(sent.first.last).to eq(max_attempts: 3, timeout: 10)
    end

    # ledger_data with limit 0 returns the marker it was given (LedgerData.cpp).
    it 'raises when a page returns the marker it was asked for' do
      serve({ 'marker' => 'm1', 'ledger_hash' => 'AB' * 32, 'ledger_index' => 100 },
            { 'marker' => 'm1', 'ledger_hash' => 'AB' * 32, 'ledger_index' => 100 })

      expect { client.request_all('ledger_data', ledger_index: 'validated', limit: 0) }
        .to raise_error(RuntimeError, /same marker again/)
    end

    it 'passes max_attempts and timeout to every page' do
      sent = serve({ 'marker' => 'm1', 'ledger_index' => 100 }, {})

      client.request_all('account_lines', account: 'rAccount', max_attempts: 5, timeout: 30)

      expect(sent.map(&:last)).to eq([{ max_attempts: 5, timeout: 30 }] * 2)
    end
  end

  describe '#summarize_account_tx' do
    it 'returns deterministic summary shape and does not mutate caller response' do
      response = {
        'result' => {
          'ledger_index_min' => 1,
          'ledger_index_max' => 100,
          'validated' => true,
          'marker' => 'm1',
          'transactions' => [{ 'hash' => 'A' }, { 'hash' => 'B' }]
        }
      }
      original = Marshal.load(Marshal.dump(response))

      summary = client.summarize_account_tx(response)

      expect(summary).to eq(
        'ledger_index_min' => 1,
        'ledger_index_max' => 100,
        'transaction_count' => 2,
        'validated' => true,
        'marker_present' => true
      )
      expect(response).to eq(original)
    end
  end

  describe '#subscribe / #unsubscribe' do
    it 'returns the response to subscribe and unsubscribe' do
      subscribed = { 'id' => 'sub', 'result' => {}, 'status' => 'success' }
      unsubscribed = { 'id' => 'unsub', 'result' => {}, 'status' => 'success' }
      expect(client).to receive(:request_with_retry).with('subscribe', { streams: ['ledger'] }).and_return(subscribed)
      expect(client).to receive(:request_with_retry).with('unsubscribe', { streams: ['ledger'] }).and_return(unsubscribed)

      expect(client.subscribe(streams: ['ledger'])).to eq(subscribed)
      expect(client.unsubscribe(streams: ['ledger'])).to eq(unsubscribed)
    end
  end

  describe 'network constants and URL resolution' do
    it 'defines canonical network URL constants' do
      expect(described_class::MAINNET_URL).to eq('wss://s1.ripple.com')
      expect(described_class::TESTNET_URL).to eq('wss://s.altnet.rippletest.net:51233')
      expect(described_class::DEVNET_URL).to eq('wss://s.devnet.rippletest.net:51233')
    end

    it 'resolves known network aliases to canonical URLs' do
      expect(described_class.new(:mainnet).url).to eq(described_class::MAINNET_URL)
      expect(described_class.new('testnet').url).to eq(described_class::TESTNET_URL)
      expect(described_class.new(:devnet).url).to eq(described_class::DEVNET_URL)
    end

    it 'preserves explicit websocket URL inputs' do
      explicit_url = 'wss://example.org:6006'
      expect(described_class.new(explicit_url).url).to eq(explicit_url)
    end

    it 'raises ArgumentError for unknown network aliases' do
      expect { described_class.new(:stagingnet) }
        .to raise_error(ArgumentError, /Unsupported network alias: stagingnet/)
    end
  end

  describe 'response correlation foundation' do
    it 'correlates known response id and removes pending entry' do
      connection = instance_double(Faye::WebSocket::Client)
      allow(connection).to receive(:send)

      client.instance_variable_set(:@connection, connection)
      id = client.request('ledger')

      expect(client.instance_variable_get(:@requests)[id]).to eq(:pending)

      client.send(:handle_message, { 'id' => id, 'result' => { 'status' => 'success' } })

      expect(client.instance_variable_get(:@requests)).not_to have_key(id)
    end

    it 'ignores unknown response ids safely' do
      connection = instance_double(Faye::WebSocket::Client)
      allow(connection).to receive(:send)

      client.instance_variable_set(:@connection, connection)
      known_id = client.request('ping')

      expect do
        client.send(:handle_message, { 'id' => 'unknown-id', 'result' => { 'status' => 'success' } })
      end.not_to raise_error

      expect(client.instance_variable_get(:@requests)[known_id]).to eq(:pending)
    end

    it 'handles duplicate response id idempotently' do
      connection = instance_double(Faye::WebSocket::Client)
      allow(connection).to receive(:send)

      client.instance_variable_set(:@connection, connection)
      id = client.request('ping')

      client.send(:handle_message, { 'id' => id, 'result' => { 'status' => 'success' } })

      expect do
        client.send(:handle_message, { 'id' => id, 'result' => { 'status' => 'success' } })
      end.not_to raise_error

      expect(client.instance_variable_get(:@requests)).not_to have_key(id)
    end
  end

  describe 'Account & Ledger public API wrappers' do
    shared_examples 'request wrapper' do |wrapper_method, command, params|
      it "sends #{command} with ##{wrapper_method} and returns the response" do
        response = { 'id' => "#{command}-id", 'result' => { 'status' => 'success' }, 'status' => 'success' }
        expect(client).to receive(:request_with_retry).with(command, params).and_return(response)

        expect(client.public_send(wrapper_method, **params)).to eq(response)
      end
    end

    it 'hands the response that arrives for the request back to the caller' do
      connection = instance_double(Faye::WebSocket::Client)
      allow(connection).to receive(:send) do |payload|
        id = JSON.parse(payload)['id']
        client.send(:handle_message, { 'id' => id, 'result' => { 'lines' => [] }, 'status' => 'success' })
      end
      client.instance_variable_set(:@connection, connection)

      expect(client.account_lines(account: 'rAccount')).to include('result' => { 'lines' => [] })
    end

    include_examples 'request wrapper', :account_channels, 'account_channels', { account: 'rAccount', destination_account: 'rDest' }
    include_examples 'request wrapper', :account_currencies, 'account_currencies', { account: 'rAccount', strict: true }
    include_examples 'request wrapper', :account_info, 'account_info', { account: 'rAccount', ledger_index: 'validated' }
    include_examples 'request wrapper', :account_lines, 'account_lines', { account: 'rAccount', peer: 'rPeer' }
    include_examples 'request wrapper', :account_nfts, 'account_nfts', { account: 'rAccount', limit: 10 }
    include_examples 'request wrapper', :account_objects, 'account_objects', { account: 'rAccount', type: 'offer' }
    include_examples 'request wrapper', :account_offers, 'account_offers', { account: 'rAccount', ledger_index: 'current' }
    include_examples 'request wrapper', :account_tx, 'account_tx', { account: 'rAccount', ledger_index_min: -1, ledger_index_max: -1, limit: 5 }
    include_examples 'request wrapper', :gateway_balances, 'gateway_balances', { account: 'rIssuer', hotwallet: ['rHotWallet'] }
    include_examples 'request wrapper', :noripple_check, 'noripple_check', { account: 'rAccount', role: 'gateway', transactions: true }
    include_examples 'request wrapper', :ledger, 'ledger', { ledger_index: 'validated', transactions: false }
    include_examples 'request wrapper', :ledger_closed, 'ledger_closed', {}
    include_examples 'request wrapper', :ledger_current, 'ledger_current', {}
    include_examples 'request wrapper', :ledger_data, 'ledger_data', { ledger_index: 'validated', limit: 2 }
    include_examples 'request wrapper', :ledger_entry, 'ledger_entry', { ledger_index: 'validated', offer: { account: 'rAccount', seq: 1 } }
  end

  describe 'response helper wrappers' do
    it 'delegates account_info_response to request_with_retry and returns its value' do
      response = { 'id' => 'info-id', 'result' => { 'status' => 'success' } }
      expect(client).to receive(:request_with_retry).and_return(response)

      expect(client.account_info_response(account: 'rAccount')).to eq(response)
    end

    it 'delegates account_tx_response to request_with_retry and returns its value' do
      response = { 'id' => 'tx-id', 'result' => { 'status' => 'success' } }
      expect(client).to receive(:request_with_retry).and_return(response)

      expect(client.account_tx_response(account: 'rAccount')).to eq(response)
    end
  end

  describe 'connection readiness' do
    it '#open? is false before the socket opens' do
      expect(client.open?).to be(false)
    end

    it '#wait_until_open returns immediately when already open' do
      client.instance_variable_set(:@open, true)

      expect(client.wait_until_open(timeout: 0.1)).to be(true)
    end

    it '#wait_until_open unblocks once the ready signal is pushed' do
      queue = client.instance_variable_get(:@ready_queue)
      Thread.new do
        sleep 0.05
        queue.push(:open)
      end

      expect(client.wait_until_open(timeout: 1)).to be(true)
    end

    it '#wait_until_open raises ConnectionError when an error signal arrives' do
      client.instance_variable_get(:@ready_queue).push([:error, 'handshake failed'])

      expect { client.wait_until_open(timeout: 1) }
        .to raise_error(XRPL::ConnectionError, /handshake failed/)
    end

    it '#wait_until_open raises Timeout::Error when the socket never opens' do
      expect { client.wait_until_open(timeout: 0.1) }
        .to raise_error(Timeout::Error, /did not open/)
    end
  end

  describe 'logging' do
    it 'stays silent (returns nil, no error) when no logger is injected' do
      expect(client.send(:log, 'hello')).to be_nil
    end

    it 'forwards messages to an injected logger at info level' do
      logger = double('logger')
      expect(logger).to receive(:info).with('hello')

      described_class.new('wss://example.com', logger: logger).send(:log, 'hello')
    end
  end

  describe 'transaction lifecycle' do
    let(:wallet) { instance_double(Wallet::Wallet) }
    let(:base_tx) do
      { 'TransactionType' => 'Payment', 'Account' => 'rSource', 'Destination' => 'rDest', 'Amount' => '1000000' }
    end

    describe '#autofill' do
      it 'fills Sequence, Fee and LastLedgerSequence from the ledger' do
        allow(client).to receive(:account_info_response)
          .and_return('result' => { 'account_data' => { 'Sequence' => 42 } })
        allow(client).to receive(:request_with_retry).with('fee')
          .and_return('result' => { 'drops' => { 'open_ledger_fee' => '12' } })
        allow(client).to receive(:request_with_retry).with('ledger_current')
          .and_return('result' => { 'ledger_current_index' => 100 })

        tx = client.autofill(base_tx)

        expect(tx['Sequence']).to eq(42)
        expect(tx['Fee']).to eq('12')
        expect(tx['LastLedgerSequence']).to eq(120)
      end

      # On a ticket Sequence is 0; the account's own sequence next to a
      # TicketSequence is refused by rippled (temSEQ_AND_TICKET).
      it 'gives a transaction on a ticket Sequence 0 and does not ask for the account sequence' do
        expect(client).not_to receive(:account_info_response)
        allow(client).to receive(:request_with_retry).with('fee')
          .and_return('result' => { 'drops' => { 'open_ledger_fee' => '12' } })
        allow(client).to receive(:request_with_retry).with('ledger_current')
          .and_return('result' => { 'ledger_current_index' => 100 })

        expect(client.autofill(base_tx.merge('TicketSequence' => 9))['Sequence']).to eq(0)
      end

      it 'never overwrites values that are already present' do
        tx = client.autofill(base_tx.merge('Sequence' => 7, 'Fee' => '5', 'LastLedgerSequence' => 9))

        expect(tx.values_at('Sequence', 'Fee', 'LastLedgerSequence')).to eq([7, '5', 9])
      end

      it 'falls back to the default fee when the server fee is unavailable' do
        allow(client).to receive(:account_info_response)
          .and_return('result' => { 'account_data' => { 'Sequence' => 1 } })
        allow(client).to receive(:request_with_retry).with('fee').and_raise(RuntimeError, 'boom')
        allow(client).to receive(:request_with_retry).with('ledger_current')
          .and_return('result' => { 'ledger_current_index' => 5 })

        expect(client.autofill(base_tx)['Fee']).to eq(described_class::DEFAULT_FEE_DROPS.to_s)
      end

      # The per-type rules themselves are covered in fee_spec; these check
      # that autofill wires them to the ledger.
      describe 'the fee by transaction type' do
        before do
          allow(client).to receive(:account_info_response)
            .and_return('result' => { 'account_data' => { 'Sequence' => 42 } })
          allow(client).to receive(:request_with_retry).with('fee')
            .and_return('result' => { 'drops' => { 'open_ledger_fee' => '10' } })
          allow(client).to receive(:request_with_retry).with('ledger_current')
            .and_return('result' => { 'ledger_current_index' => 100 })
        end

        it 'scales for multisigning' do
          expect(client.autofill(base_tx, signers_count: 2)['Fee']).to eq('30')
        end

        it 'charges an EscrowFinish for its Fulfillment' do
          tx = { 'TransactionType' => 'EscrowFinish', 'Account' => 'rSource', 'Fulfillment' => 'A0' * 32 }

          expect(client.autofill(tx)['Fee']).to eq('350')
        end

        it 'charges an AccountDelete the owner reserve from server_state' do
          allow(client).to receive(:request_with_retry).with('server_state')
            .and_return('result' => { 'state' => { 'validated_ledger' => { 'reserve_inc' => 200_000 } } })

          tx = { 'TransactionType' => 'AccountDelete', 'Account' => 'rSource', 'Destination' => 'rDest' }

          expect(client.autofill(tx)['Fee']).to eq('200000')
        end

        # rippled checks the reserve-priced fee against the reserve scaled for
        # load (Transactor::checkFee), as it does every other fee.
        it 'scales the owner reserve by the factor the open ledger fee carries' do
          allow(client).to receive(:request_with_retry).with('fee')
            .and_return('result' => { 'drops' => { 'base_fee' => '10', 'open_ledger_fee' => '25' } })
          allow(client).to receive(:request_with_retry).with('server_state')
            .and_return('result' => { 'state' => { 'validated_ledger' => { 'reserve_inc' => 200_001 } } })

          tx = { 'TransactionType' => 'AccountDelete', 'Account' => 'rSource', 'Destination' => 'rDest' }

          expect(client.autofill(tx)['Fee']).to eq('500003')
        end

        # open_ledger_fee is rounded to whole drops; the levels are not.
        it 'scales the reserve by the fee levels and rounds once' do
          allow(client).to receive(:request_with_retry).with('fee').and_return(
            'result' => { 'drops' => { 'base_fee' => '10', 'open_ledger_fee' => '5318' },
                          'levels' => { 'reference_level' => '256', 'open_ledger_level' => '136125' } }
          )
          allow(client).to receive(:request_with_retry).with('server_state')
            .and_return('result' => { 'state' => { 'validated_ledger' => { 'reserve_inc' => 200_000 } } })

          tx = { 'TransactionType' => 'AccountDelete', 'Account' => 'rSource', 'Destination' => 'rDest' }

          expect(client.autofill(tx)['Fee']).to eq('106347657')
        end

        it 'does not ask for the reserve when the type does not need it' do
          expect(client).not_to receive(:request_with_retry).with('server_state')

          client.autofill(base_tx)
        end

        it 'raises rather than guess the reserve' do
          allow(client).to receive(:request_with_retry).with('server_state')
            .and_return('result' => { 'state' => {} })

          tx = { 'TransactionType' => 'AccountDelete', 'Account' => 'rSource', 'Destination' => 'rDest' }

          expect { client.autofill(tx) }.to raise_error(XRPL::TransactionError, /owner reserve/)
        end

        it 'caps the fee at max_fee_drops' do
          allow(client).to receive(:request_with_retry).with('fee')
            .and_return('result' => { 'drops' => { 'open_ledger_fee' => '5000' } })
          capped = described_class.new('wss://example.com', max_fee_drops: 100)
          allow(capped).to receive(:account_info_response)
            .and_return('result' => { 'account_data' => { 'Sequence' => 42 } })
          allow(capped).to receive(:request_with_retry).with('fee')
            .and_return('result' => { 'drops' => { 'open_ledger_fee' => '5000' } })
          allow(capped).to receive(:request_with_retry).with('ledger_current')
            .and_return('result' => { 'ledger_current_index' => 100 })

          expect(capped.autofill(base_tx)['Fee']).to eq('100')
        end
      end

      # The rules themselves are covered in batch_spec and fee_spec.
      describe 'a Batch' do
        let(:batch) do
          inner = ->(account) { { 'RawTransaction' => base_tx.merge('Account' => account) } }
          { 'TransactionType' => 'Batch', 'Account' => 'rSource', 'Flags' => 0x10000,
            'RawTransactions' => [inner.call('rSource'), inner.call('rOther')] }
        end

        before do
          allow(client).to receive(:account_info_response) do |account:, **|
            seq = { 'rSource' => 42, 'rOther' => 7 }.fetch(account)
            { 'result' => { 'account_data' => { 'Sequence' => seq } } }
          end
          allow(client).to receive(:request_with_retry).with('fee')
            .and_return('result' => { 'drops' => { 'open_ledger_fee' => '10' } })
          allow(client).to receive(:request_with_retry).with('ledger_current')
            .and_return('result' => { 'ledger_current_index' => 100 })
        end

        it 'prepares the inner transactions and charges for the signature to come' do
          tx = client.autofill(batch, batch_signatures: 1)
          txs = tx['RawTransactions'].map { |w| w['RawTransaction'] }

          expect(tx['Sequence']).to eq(42)
          expect(txs.map { |t| t.values_at('Sequence', 'Fee', 'SigningPubKey', 'Flags') })
            .to eq([[43, '0', '', 0x40000000], [7, '0', '', 0x40000000]])
          # (2 + 1) × 10 for the Batch, 10 for each inner Payment
          expect(tx['Fee']).to eq('50')
        end

        it 'gives an outer transaction on a ticket Sequence 0 rather than the account sequence' do
          tx = client.autofill(batch.merge('TicketSequence' => 9))

          expect(tx['Sequence']).to eq(0)
          expect(tx['RawTransactions'][0]['RawTransaction']['Sequence']).to eq(42)
        end

        it 'refuses a Batch the ledger would refuse, before asking for a fee' do
          expect(client).not_to receive(:request_with_retry).with('fee')

          expect { client.autofill(batch.merge('Flags' => 0)) }.to raise_error(ArgumentError, /exactly one/)
        end

        it 'keeps the hint out of the transaction, whether or not Fee is preset' do
          expect(client.autofill(batch, batch_signatures: 1).keys).not_to include('BatchSignatures')
          expect(client.autofill(batch.merge('Fee' => '99'), batch_signatures: 1)['Fee']).to eq('99')
        end
      end
    end

    describe '#submit' do
      it 'signs with the wallet and submits the resulting tx_blob' do
        allow(wallet).to receive(:sign).and_return('tx_blob' => 'DEADBEEF', 'hash' => 'HASH1')

        captured = nil
        allow(client).to receive(:request_with_response) do |command, params, **_opts|
          captured = [command, params]
          { 'result' => { 'engine_result' => 'tesSUCCESS' } }
        end

        tx = base_tx.merge('Sequence' => 1, 'Fee' => '10', 'LastLedgerSequence' => 100)
        response = client.submit(tx, wallet: wallet, autofill: false)

        expect(captured[0]).to eq('submit')
        expect(captured[1]).to include('tx_blob' => 'DEADBEEF')
        expect(response.dig('result', 'engine_result')).to eq('tesSUCCESS')
      end
    end

    describe '#submit_and_wait' do
      before { allow(wallet).to receive(:sign).and_return('tx_blob' => 'DEADBEEF', 'hash' => 'HASH1') }

      it 'raises ArgumentError when LastLedgerSequence is missing' do
        expect { client.submit_and_wait(base_tx, wallet: wallet, autofill: false) }
          .to raise_error(ArgumentError, /LastLedgerSequence/)
      end

      it 'returns the validated tx response' do
        tx = base_tx.merge('LastLedgerSequence' => 100)
        allow(client).to receive(:request_with_response)
          .and_return('result' => { 'engine_result' => 'tesSUCCESS' })
        allow(client).to receive(:request_with_retry) do |command, *|
          { 'result' => { 'validated' => true, 'meta' => {} } } if command == 'tx'
        end

        result = client.submit_and_wait(tx, wallet: wallet, autofill: false, timeout: 5)

        expect(result.dig('result', 'validated')).to be(true)
      end

      it 'raises TransactionError when the transaction fails on-ledger' do
        tx = base_tx.merge('LastLedgerSequence' => 100)
        allow(client).to receive(:request_with_response)
          .and_return('result' => { 'engine_result' => 'tecUNFUNDED_PAYMENT' })
        allow(client).to receive(:request_with_retry) do |command, *|
          { 'result' => { 'error' => 'somethingBad' } } if command == 'tx'
        end

        expect { client.submit_and_wait(tx, wallet: wallet, autofill: false, timeout: 5) }
          .to raise_error(XRPL::TransactionError, /failed/)
      end

      it 'raises TransactionError when the ledger passes LastLedgerSequence before validation' do
        tx = base_tx.merge('LastLedgerSequence' => 100)
        allow(client).to receive(:request_with_response)
          .and_return('result' => { 'engine_result' => 'tesSUCCESS' })
        allow(client).to receive(:request_with_retry) do |command, *|
          { 'result' => { 'error' => 'txnNotFound' } } if command == 'tx'
        end
        allow(client).to receive(:current_ledger_index).and_return(101)

        expect { client.submit_and_wait(tx, wallet: wallet, autofill: false, timeout: 5) }
          .to raise_error(XRPL::TransactionError, /passed/)
      end
    end
  end
end