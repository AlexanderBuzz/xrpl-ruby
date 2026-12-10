# frozen_string_literal: true

module XRPL
  # The fee a transaction needs, in drops, by transaction type.
  #
  # rippled charges most transactions the network's base fee, but not all of
  # them: an EscrowFinish pays for the size of its Fulfillment, AccountDelete,
  # AMMCreate and LedgerStateFix cost an owner reserve rather than a fee, a
  # Batch pays for its signatures and its inner transactions, and the
  # confidential MPT transactions cost ten base fees. Multisigning adds one
  # base fee per signature, except to an owner reserve. The rules are rippled
  # 3.5.0's (calculateBaseFee of each transactor); xrpl.js applies the same
  # ones in its autofill, except that it charges LedgerStateFix the base fee
  # and adds signatures to a reserve.
  #
  # This module is pure: it takes the base fee and, when a type needs it, a
  # way to get the owner reserve. XRPL::Client wires it to the ledger.
  module Fee
    # Where an ordinary fee is capped, so that a spike in the open ledger fee
    # cannot burn an account. The reserve-priced types are not capped: their
    # cost is what it is.
    MAX_FEE_DROPS = 2_000_000

    # Types whose cost is the owner reserve (reserve_inc), not a fee.
    RESERVE_PRICED = %w[AccountDelete AMMCreate LedgerStateFix].freeze

    # rippled's kCONFIDENTIAL_FEE_MULTIPLIER: extra base fees on top of the
    # standard one, so ten in total.
    CONFIDENTIAL_MPT_MULTIPLIER = 9

    CONFIDENTIAL_MPT_TYPES = %w[
      ConfidentialMPTConvert ConfidentialMPTConvertBack ConfidentialMPTSend
      ConfidentialMPTClawback ConfidentialMPTMergeInbox
      ConfidentialMPTHolderKeyUpdate ConfidentialMPTMirrorUpdate
    ].freeze

    module_function

    # @param transaction [Hash, XRPL::Transaction] the transaction, with its
    #   TransactionType
    # @param base_fee [Integer] the network's base fee in drops
    # @param signers_count [Integer] number of signatures for multisign scaling
    # @param max_fee [Integer] cap for ordinary fees
    # @param owner_reserve [Integer, #call, nil] the owner reserve in drops,
    #   or something that fetches it; only consulted for the reserve-priced
    #   types
    # @param batch_signatures [Integer] for a Batch: the signatures its
    #   BatchSigners will carry once collected. Ignored when the Batch already
    #   carries BatchSigners, which are counted instead.
    # @return [Integer] the fee in drops, rounded up
    def calculate(transaction, base_fee:, signers_count: 0, max_fee: MAX_FEE_DROPS, owner_reserve: nil,
                  batch_signatures: 0)
      tx = to_hash(transaction)
      type = field(tx, 'TransactionType')
      base_fee = Integer(base_fee)

      fee = Rational(base_fee)
      reserve_priced = RESERVE_PRICED.include?(type)
      # The part of a fee that is an owner reserve; the cap never reaches it.
      uncapped = 0r

      if type == 'EscrowFinish' && field(tx, 'Fulfillment')
        # Base fee × (33 + Fulfillment size in bytes / 16), the division in
        # whole blocks as rippled does it (EscrowFinish::calculateBaseFee)
        bytes = (field(tx, 'Fulfillment').to_s.length + 1) / 2
        fee = Rational(base_fee * (33 + (bytes / 16)))
      elsif reserve_priced
        fee = Rational(resolve_owner_reserve(owner_reserve, type))
      elsif type == 'Batch'
        inner = Array(field(tx, 'RawTransactions')).map do |raw|
          wrapper = to_hash(raw)
          to_hash(field(wrapper, 'RawTransaction') || wrapper)
        end
        inner_fees = inner.map do |inner_tx|
          [inner_tx, calculate(inner_tx, base_fee: base_fee, max_fee: max_fee, owner_reserve: owner_reserve)]
        end
        # An inner AccountDelete, AMMCreate or LedgerStateFix pays its reserve
        # in full, also inside a Batch; only the rest is capped.
        uncapped = inner_fees.select { |inner_tx, _| RESERVE_PRICED.include?(field(inner_tx, 'TransactionType')) }
                             .sum(0r) { |_, inner_fee| inner_fee }
        # XLS-56 §2.2: (2 + signatures in BatchSigners) × base fee + inner fees
        fee = base_fee * (2 + batch_signature_count(tx, batch_signatures)) +
              inner_fees.sum(0r) { |_, inner_fee| inner_fee } - uncapped
      elsif CONFIDENTIAL_MPT_TYPES.include?(type)
        fee += base_fee * CONFIDENTIAL_MPT_MULTIPLIER
      end

      # Multisigned: base fee × (1 + number of signatures). An owner reserve
      # takes no signatures (Transactor::calculateOwnerReserveFee).
      fee += base_fee * signers_count if signers_count.to_i.positive? && !reserve_priced

      fee = [fee, Rational(max_fee)].min unless reserve_priced
      (fee + uncapped).ceil
    end

    def batch_signature_count(batch, expected)
      signers = field(batch, 'BatchSigners')
      return Integer(expected || 0) if signers.nil? || signers.empty?

      Batch.signature_count(signers)
    end

    # A transaction model or a Hash, as a Hash.
    def to_hash(transaction)
      transaction.respond_to?(:to_h) ? transaction.to_h : transaction
    end

    # A field under its ledger name, with string or symbol keys.
    def field(tx, name)
      tx[name] || tx[name.to_sym]
    end

    def resolve_owner_reserve(owner_reserve, type)
      reserve = owner_reserve.respond_to?(:call) ? owner_reserve.call : owner_reserve
      raise ArgumentError, "#{type} costs the owner reserve, which was not given" if reserve.nil?

      Integer(reserve)
    end
  end
end
