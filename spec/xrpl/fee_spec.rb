# frozen_string_literal: true

# The rules are the ones xrpl.js applies in calculateFeePerTransactionType;
# the numbers below are worked from them with a base fee of 10 drops.
RSpec.describe XRPL::Fee do
  # A positional options hash, so that a braces-less string-keyed hash is the
  # transaction and not swallowed as keywords.
  def fee(tx, opts = {})
    described_class.calculate(tx, base_fee: 10, **opts)
  end

  it 'charges an ordinary transaction the base fee' do
    expect(fee('TransactionType' => 'Payment')).to eq(10)
  end

  it 'accepts a transaction model' do
    expect(fee(XRPL::Transaction::Payment.new)).to eq(10)
  end

  it 'adds one base fee per signature for a multisigned transaction' do
    expect(fee({ 'TransactionType' => 'Payment' }, signers_count: 2)).to eq(30)
  end

  describe 'EscrowFinish' do
    it 'pays for the size of its Fulfillment: base × (33 + bytes / 16)' do
      # 32 bytes: 10 × (33 + 2) = 350
      expect(fee('TransactionType' => 'EscrowFinish', 'Fulfillment' => 'A0' * 32)).to eq(350)
    end

    # rippled 3.5.0 EscrowFinish::calculateBaseFee: base × (32 + size / 16)
    # in integer arithmetic, plus the base fee.
    it 'counts whole 16 byte blocks, as rippled does' do
      # 39 bytes: 10 × (33 + 2) = 350
      expect(fee('TransactionType' => 'EscrowFinish', 'Fulfillment' => 'A0' * 39)).to eq(350)
      # 4 bytes, symbol keys: 10 × 33 = 330
      expect(fee({ TransactionType: 'EscrowFinish', Fulfillment: 'A0028000' })).to eq(330)
    end

    it 'costs the base fee without a Fulfillment' do
      expect(fee('TransactionType' => 'EscrowFinish')).to eq(10)
    end
  end

  describe 'the reserve-priced types' do
    %w[AccountDelete AMMCreate LedgerStateFix].each do |type|
      it "charges #{type} the owner reserve instead of a fee" do
        expect(fee({ 'TransactionType' => type }, owner_reserve: 200_000)).to eq(200_000)
      end
    end

    it 'fetches the reserve lazily' do
      fetched = false
      fee({ 'TransactionType' => 'Payment' }, owner_reserve: -> { fetched = true })
      expect(fetched).to be false

      expect(fee({ 'TransactionType' => 'AccountDelete' }, owner_reserve: -> { fetched = true; 200_000 }))
        .to eq(200_000)
      expect(fetched).to be true
    end

    it 'is not capped' do
      expect(fee({ 'TransactionType' => 'AMMCreate' }, owner_reserve: 5_000_000, max_fee: 100))
        .to eq(5_000_000)
    end

    # Transactor::calculateOwnerReserveFee returns the reserve alone.
    it 'adds no signatures to the reserve of a multisigned transaction' do
      expect(fee({ 'TransactionType' => 'LedgerStateFix' }, owner_reserve: 200_000, signers_count: 2))
        .to eq(200_000)
    end

    it 'refuses to guess the reserve' do
      expect { fee('TransactionType' => 'AccountDelete') }
        .to raise_error(ArgumentError, /owner reserve/)
    end

    # VaultCreate has no calculateBaseFee of its own in rippled (3.3.0 to
    # 3.5.0), so it costs the base fee like any other transaction.
    it 'leaves VaultCreate at the base fee' do
      expect(fee('TransactionType' => 'VaultCreate')).to eq(10)
    end
  end

  it 'charges a Batch two base fees plus those of its inner transactions' do
    batch = {
      'TransactionType' => 'Batch',
      'RawTransactions' => [
        { 'RawTransaction' => { 'TransactionType' => 'Payment' } },
        { 'RawTransaction' => { 'TransactionType' => 'EscrowFinish', 'Fulfillment' => 'A0' * 32 } }
      ]
    }

    expect(fee(batch)).to eq(20 + 10 + 350)
  end

  # XLS-56 §2.2: (2 + signatures in BatchSigners) × base fee + inner fees.
  describe 'a Batch over several accounts' do
    let(:inner) do
      [{ 'RawTransaction' => { 'TransactionType' => 'Payment', 'Fee' => '0' } },
       { 'RawTransaction' => { 'TransactionType' => 'Payment', 'Fee' => '0' } }]
    end
    let(:batch) { { 'TransactionType' => 'Batch', 'RawTransactions' => inner } }

    it 'pays one base fee per signature it will collect' do
      expect(fee(batch, batch_signatures: 1)).to eq(30 + 20)
    end

    it 'counts the BatchSigners it already carries, nested signers included' do
      signed = batch.merge('BatchSigners' => [
        { 'BatchSigner' => { 'Account' => 'rA', 'SigningPubKey' => '02AB', 'TxnSignature' => 'CD' } },
        { 'BatchSigner' => { 'Account' => 'rB', 'Signers' => [{ 'Signer' => {} }, { 'Signer' => {} }] } }
      ])

      expect(fee(signed)).to eq(50 + 20)
      expect(fee(signed, batch_signatures: 1)).to eq(50 + 20)
    end

    it 'is capped like any ordinary fee, as in xrpl.js' do
      expect(fee(batch, batch_signatures: 1, max_fee: 40)).to eq(40)
    end

    # rippled accepts AccountDelete, AMMCreate and LedgerStateFix as inner
    # transactions (Batch.h kDisabledTxTypes lists only vault and lending
    # types), and each pays its reserve in full.
    it 'caps only the part of the fee that is not an inner reserve' do
      batch = {
        'TransactionType' => 'Batch',
        'RawTransactions' => [
          { 'RawTransaction' => { 'TransactionType' => 'LedgerStateFix' } },
          { 'RawTransaction' => { 'TransactionType' => 'Payment' } }
        ]
      }

      expect(fee(batch, owner_reserve: 200_000, max_fee: 100_000)).to eq(200_030)
      expect(fee(batch, owner_reserve: 200_000, max_fee: 25)).to eq(200_025)
    end

    it 'counts the nested signers of BatchSigners given with symbol keys' do
      batch = { TransactionType: 'Batch',
                RawTransactions: [{ RawTransaction: { TransactionType: 'Payment' } },
                                  { RawTransaction: { TransactionType: 'Payment' } }],
                BatchSigners: [{ BatchSigner: { Account: 'rB', Signers: [{ Signer: {} }, { Signer: {} }] } }] }

      # (2 + 2 signatures) × 10 + 2 × 10
      expect(fee(batch, batch_signatures: 2)).to eq(60)
    end

    it 'reads the type of an inner transaction given as a model or with symbol keys' do
      models = { 'TransactionType' => 'Batch', 'RawTransactions' => [
        { 'RawTransaction' => XRPL::Transaction::AccountDelete.new('Account' => 'rA', 'Destination' => 'rB') },
        { 'RawTransaction' => XRPL::Transaction::Payment.new('Account' => 'rA', 'Destination' => 'rB', 'Amount' => '1') }
      ] }
      symbols = { 'TransactionType' => 'Batch', 'RawTransactions' => [
        { RawTransaction: { TransactionType: 'LedgerStateFix' } },
        { 'RawTransaction' => { 'TransactionType' => 'Payment' } }
      ] }

      expect(fee(models, owner_reserve: 200_000, max_fee: 100_000)).to eq(200_030)
      expect(fee(symbols, owner_reserve: 200_000, max_fee: 100_000)).to eq(200_030)
    end

    it 'ignores batch_signatures for other types' do
      expect(fee({ 'TransactionType' => 'Payment' }, batch_signatures: 3)).to eq(10)
    end
  end

  # rippled 3.5.0: every confidential MPT transactor adds
  # kConfidentialFeeMultiplier (9) base fees to the standard one.
  %w[ConfidentialMPTConvert ConfidentialMPTConvertBack ConfidentialMPTSend ConfidentialMPTClawback
     ConfidentialMPTMergeInbox ConfidentialMPTHolderKeyUpdate ConfidentialMPTMirrorUpdate].each do |type|
    it "charges #{type} ten base fees" do
      expect(fee('TransactionType' => type)).to eq(100)
    end
  end

  it 'caps an ordinary fee at max_fee' do
    expect(described_class.calculate({ 'TransactionType' => 'Payment' }, base_fee: 5_000_000))
      .to eq(described_class::MAX_FEE_DROPS)
    expect(described_class.calculate({ 'TransactionType' => 'Payment' }, base_fee: 500, max_fee: 100))
      .to eq(100)
  end
end
