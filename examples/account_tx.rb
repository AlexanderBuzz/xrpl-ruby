# frozen_string_literal: true

require_relative '../lib/xrpl-ruby'
require 'json'

client = XRPL::Client.new(XRPL::Client::TESTNET_URL)
client.connect!

response = client.account_tx(
  account: 'rfvvroBArQixuN2z1eLAsZchXwMdo7Ds9A',
  ledger_index_min: -1,
  ledger_index_max: -1,
  limit: 5
)

puts JSON.pretty_generate(client.summarize_account_tx(response))

client.disconnect