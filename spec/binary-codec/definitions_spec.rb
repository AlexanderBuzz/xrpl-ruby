# frozen_string_literal: true

require 'json'

# Structural checks on definitions.json.
#
# The file is a generated artifact, taken verbatim from XRPLF. Syncing it can
# introduce a type or a field the codec has no implementation for, and nothing
# else in the suite would notice until someone tried to serialise the field:
# the August 2026 sync surfaced `Number`, which 17 serialised fields had been
# referencing without a class existing for it.
#
# These specs fail on that class of drift rather than on any particular
# revision of the file, so a future sync does not need them rewritten.
RSpec.describe 'definitions.json' do
  DEFINITIONS = JSON.parse(
    File.read(File.expand_path('../../lib/binary-codec/enums/definitions.json', __dir__))
  ).freeze

  # `Unknown` is the sentinel type of the Invalid and Generic pseudo-fields.
  # It has no wire representation and needs no class.
  UNIMPLEMENTABLE_TYPES = %w[Unknown Done NotPresent].freeze

  def self.serialised_field_types
    DEFINITIONS['FIELDS']
      .select { |(_, info)| info['isSerialized'] }
      .map { |(_, info)| info['type'] }
      .uniq - UNIMPLEMENTABLE_TYPES
  end

  describe 'type coverage' do
    serialised_field_types.sort.each do |type|
      it "resolves #{type} to a class" do
        expect(BinaryCodec::SerializedType.get_type_by_name(type))
          .to be < BinaryCodec::SerializedType
      end
    end
  end

  describe 'field integrity' do
    it 'gives every field a type that appears in TYPES' do
      unknown = DEFINITIONS['FIELDS'].reject do |(_, info)|
        DEFINITIONS['TYPES'].key?(info['type'])
      end

      expect(unknown.map(&:first)).to be_empty
    end

    it 'resolves every serialised field through Definitions' do
      definitions = BinaryCodec::Definitions.instance

      missing = DEFINITIONS['FIELDS']
                .select { |(_, info)| info['isSerialized'] }
                .reject { |(_, info)| UNIMPLEMENTABLE_TYPES.include?(info['type']) }
                .map(&:first)
                .reject { |name| definitions.get_field_instance(name) }

      expect(missing).to be_empty
    end
  end

  # The file is what a rippled 3.5.0 node reports through `server_definitions`
  # (the Testnet node, build 3.5.0-rc6, December 2026), checked entry by entry
  # against the macros of the rippled 3.5.0 tag. `hash` is the node's own
  # digest of the tables, so a change to any entry fails this group and has
  # to be argued for.
  describe 'parity with rippled 3.5.0' do
    it 'carries the digest rippled 3.5.0 reports for these tables' do
      expect(DEFINITIONS['hash'])
        .to eq('E4538EC5BCAC8A5811C7DB7311A426E108C6545E7481652DE8F2A8FDC7425191')
      expect(DEFINITIONS['FIELDS'].size).to eq(376)
      expect(DEFINITIONS['TRANSACTION_TYPES'].size).to eq(87)
      expect(DEFINITIONS['LEDGER_ENTRY_TYPES'].size).to eq(33)
      expect(DEFINITIONS['TRANSACTION_RESULTS'].size).to eq(203)
    end

    it 'knows the LendingProtocolV1_1 fields' do
      names = DEFINITIONS['FIELDS'].map(&:first)

      expect(names).to include('VaultKind', 'SubscriptionDate', 'RedemptionDate',
                               'LEVersion', 'ContractResult')
      expect(DEFINITIONS['TRANSACTION_FORMATS']['VaultCreate'].map { |f| f['name'] })
        .to include('VaultKind', 'SubscriptionDate', 'RedemptionDate')
    end

    # 3.4.0 left these out while they were only on the development branch;
    # 3.5.0 releases them with the ordinals they had there.
    it 'carries the key epoch fields' do
      fields = DEFINITIONS['FIELDS'].to_h

      expect(%w[IssuerKeyEpoch AuditorKeyEpoch IssuerKeyMirrorEpoch AuditorKeyMirrorEpoch]
               .map { |name| [fields[name]['type'], fields[name]['nth']] })
        .to eq([['UInt32', 77], ['UInt32', 78], ['UInt32', 79], ['UInt32', 80]])
    end

    it 'knows the transaction types and the ledger entry rippled 3.5.0 adds' do
      expect(DEFINITIONS['TRANSACTION_TYPES']).to include(
        'ConfidentialMPTMirrorUpdate' => 92, 'ConfidentialMPTHolderKeyUpdate' => 93,
        'TransactionProposalCancel' => 94, 'TransactionProposalCreate' => 95
      )
      expect(DEFINITIONS['LEDGER_ENTRY_TYPES']).to include('TransactionProposal' => 145)
    end

    it 'gives EscrowCreate and EscrowFinish the SmartEscrow fields' do
      names = ->(type) { DEFINITIONS['TRANSACTION_FORMATS'][type].map { |f| f['name'] } }

      expect(names.call('EscrowCreate')).to include('Bytecode', 'Data')
      expect(names.call('EscrowFinish')).to include('Gas')
    end

    it 'knows the flags rippled 3.5.0 adds' do
      expect(DEFINITIONS['TRANSACTION_FLAGS']['LoanBrokerSet']).to eq('tfLoanBrokerPrivate' => 0x00010000)
      expect(DEFINITIONS['LEDGER_ENTRY_FLAGS']['LoanBroker']).to eq('lsfLoanBrokerPrivate' => 0x00010000)
      expect(DEFINITIONS['TRANSACTION_FLAGS']['ConfidentialMPTHolderKeyUpdate']).to eq(
        'tfHolderKeyRotation' => 0x00010000, 'tfHolderKeyRecovery' => 0x00020000,
        'tfCancelRecovery' => 0x00040000
      )
    end

    it 'knows the result codes rippled 3.5.0 adds' do
      expect(DEFINITIONS['TRANSACTION_RESULTS']).to include(
        'temINVALID_BYTECODE' => -247, 'tefNO_BYTECODE' => -175, 'tefBYTECODE_NOT_INCLUDED' => -174,
        'tefTEMP_DISABLED' => -173, 'tefEXCEEDS_LIMIT' => -172, 'terTICKET_RESERVED' => -82,
        'tecOUT_OF_GAS' => 201, 'tecBYTECODE_REJECTED' => 202
      )
    end

    {
      'EscrowCreate with Bytecode and Data' => {
        'TransactionType' => 'EscrowCreate', 'Account' => 'rf1BiGeXwwQoi8Z2ueFYTEXSwuJYfV2Jpn',
        'Destination' => 'rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh', 'Amount' => '1000',
        'FinishAfter' => 800_000_000, 'Bytecode' => '0061736D01000000', 'Data' => 'CAFE'
      },
      'EscrowFinish with Gas' => {
        'TransactionType' => 'EscrowFinish', 'Account' => 'rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh',
        'Owner' => 'rf1BiGeXwwQoi8Z2ueFYTEXSwuJYfV2Jpn', 'OfferSequence' => 7, 'Gas' => 100_000
      },
      'ConfidentialMPTHolderKeyUpdate with a flag' => {
        'TransactionType' => 'ConfidentialMPTHolderKeyUpdate', 'Account' => 'rf1BiGeXwwQoi8Z2ueFYTEXSwuJYfV2Jpn',
        'Flags' => 0x00010000, 'MPTokenIssuanceID' => '00000004A407AF5856CCF3C42619DAA925813FC955C72983'
      },
      'TransactionProposalCreate' => {
        'TransactionType' => 'TransactionProposalCreate', 'Account' => 'rf1BiGeXwwQoi8Z2ueFYTEXSwuJYfV2Jpn',
        'Expiration' => 800_000_000,
        'ProposedTransaction' => {
          'TransactionType' => 'Payment', 'Account' => 'rf1BiGeXwwQoi8Z2ueFYTEXSwuJYfV2Jpn',
          'Destination' => 'rHb9CJAWyB4rj91VRWn96DkukG4bwdtyTh', 'Amount' => '1000'
        }
      },
      'TransactionProposalCancel' => {
        'TransactionType' => 'TransactionProposalCancel', 'Account' => 'rf1BiGeXwwQoi8Z2ueFYTEXSwuJYfV2Jpn',
        'ProposalID' => 'B5C54654221F154347679B97AE7791CBEF5E6772A3F894F9C781B8F1B400F89F'
      },
      'an MPTokenIssuance with key epochs' => {
        'LedgerEntryType' => 'MPTokenIssuance', 'Flags' => 0, 'IssuerKeyEpoch' => 3, 'AuditorKeyEpoch' => 1
      }
    }.each do |name, json|
      it "round-trips #{name} through the codec" do
        expect(BinaryCodec.binary_to_json(BinaryCodec.json_to_binary(json))).to eq(json)
      end
    end

    # rippled 3.4.0 dropped the 27 Hook* fields plus EmitGeneration and
    # EmittedTxn; Hooks is a Xahau feature and was never activated on the XRP
    # Ledger. Six other Emit* fields survive in 3.4.0's sfields.macro, so
    # they stay.
    it 'carries no Hook fields' do
      names = DEFINITIONS['FIELDS'].map(&:first)

      expect(names.grep(/\AHook/)).to be_empty
      expect(names).to include('EmitBurden')
    end
  end

  # Nothing in the codec behaves differently because of the entries below -
  # no fixture exercises them yet - so without these checks a revert to an
  # older definitions.json would go unnoticed.
  describe 'sync with the reference definitions' do
    it 'uses the reference names for the wide hash types' do
      expect(DEFINITIONS['TYPES']).to include('Hash384' => 22, 'Hash512' => 23)
      expect(DEFINITIONS['TYPES'].keys).not_to include('UInt384', 'UInt512')
    end

    it 'knows the Sponsorship ledger entry and transactions' do
      expect(DEFINITIONS['LEDGER_ENTRY_TYPES']).to have_key('Sponsorship')
      expect(DEFINITIONS['TRANSACTION_TYPES'])
        .to include('SponsorshipSet', 'SponsorshipTransfer')
    end

    it 'knows the confidential MPT transactions' do
      expect(DEFINITIONS['TRANSACTION_TYPES']).to include(
        'ConfidentialMPTSend', 'ConfidentialMPTClawback', 'ConfidentialMPTConvert',
        'ConfidentialMPTConvertBack', 'ConfidentialMPTMergeInbox'
      )
    end

    it 'carries the MPT and sponsorship fields' do
      names = DEFINITIONS['FIELDS'].map(&:first)

      expect(names).to include('TakerGetsMPT', 'TakerPaysMPT', 'ReferenceHolding')
      expect(names).to include('Sponsor', 'Sponsee', 'SponsorSignature')
      expect(names).to include('ImmutableFlags')
      expect(names).not_to include('MutableFlags') # renamed upstream
    end

    # tecHOOK_REJECTED is a Xahau result code and has no place in the XRP
    # Ledger definitions. It was present before the August 2026 sync.
    it 'carries no Xahau result codes' do
      expect(DEFINITIONS['TRANSACTION_RESULTS']).not_to have_key('tecHOOK_REJECTED')
    end
  end

  # Every type is called as to_json(definitions, field_name) from STObject. A
  # zero-arity to_json raises ArgumentError for every nested occurrence of that
  # type - which is how Currency silently dropped BaseAsset and QuoteAsset from
  # PriceDataSeries until August 2026.
  describe 'the to_json contract' do
    it 'is honoured by every serialized type' do
      offenders = ObjectSpace.each_object(Class)
                             .select { |k| k <= BinaryCodec::SerializedType }
                             .select do |k|
        method = k.instance_method(:to_json)
        method.owner.to_s.start_with?('BinaryCodec') && method.arity.zero?
      end

      expect(offenders.map(&:name)).to be_empty
    end
  end
end
