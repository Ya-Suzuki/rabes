# frozen_string_literal: true

require "bigdecimal"
require "date"
require "json"
require_relative "../../lib/rabes"
require_relative "../support/test_actors"

RSpec.describe Rabes::Cluster::Codec do
  Line = Data.define(:sku, :tags)

  class WithReason < Rabes::Rejected
    attr_reader :reason

    def initialize(reason, detail:)
      @reason = reason
      @detail = detail
      super("refused: #{reason}")
    end
  end

  def round_trip(value) = described_class.load(JSON.parse(JSON.generate(described_class.dump(value))))

  [nil, true, 1, 2**80, 1.5, Float::INFINITY, "あ", :sym, [1, [:a]], { a: 1, "a" => 2, 3 => nil }, { "$" => "s", "v" => "x" },
   Line["x", { list: [:a, "b"] }], Time.at(1, 123_456_789, :nsec).utc, Time.at(5).localtime("+09:00"), Date.new(2026, 12, 22),
   BigDecimal("1.10"), Rational(1, 3), "\xFF\x00".b, "あ".encode("Shift_JIS")].each do |value|
    it "keeps #{value.inspect} as it is" do
      result = round_trip(value)
      expect(result).to eq(value)
      expect(result.class).to eq(value.class)
      expect(result.encoding).to eq(value.encoding) if value.is_a?(String)
    end
  end

  it "refuses other objects" do
    expect { described_class.dump(Object.new) }.to raise_error(described_class::Unsupported)
    expect { described_class.load({ "$" => "d", "c" => "File", "v" => {} }) }.to raise_error(described_class::Unsupported)
  end

  it "keeps the class, message and details of a rejection" do
    error = described_class.load_rejection(*JSON.parse(JSON.generate(described_class.dump_rejection(WithReason.new(:low, detail: 3)))))
    expect(error).to be_a(WithReason).and have_attributes(message: "refused: low", reason: :low)
  end
end
