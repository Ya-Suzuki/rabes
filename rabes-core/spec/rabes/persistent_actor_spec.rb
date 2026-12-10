# frozen_string_literal: true

require_relative "../../lib/rabes"
require_relative "../../examples/bank_account"

RSpec.describe Rabes::PersistentActor do
  let(:event_store) { Rabes::EventStore::Memory.new }

  before do
    Rabes.configure { |c| c.event_store = event_store }
  end

  describe BankAccount do
    subject(:account) { BankAccount.new("test-account") }

    describe "#initial_state" do
      it "starts with zero balance" do
        expect(account.balance).to eq(0)
      end
    end

    describe "#deposit" do
      it "increases balance" do
        account.deposit(500)

        expect(account.balance).to eq(500)
      end

      it "persists event" do
        account.deposit(500)

        events = event_store.read_stream("BankAccount-test-account")
        expect(events.size).to eq(1)
        expect(events.first).to eq(BankAccount::MoneyDeposited[500])
      end
    end

    describe "#withdraw" do
      before { account.deposit(1000) }

      it "decreases balance" do
        account.withdraw(300)

        expect(account.balance).to eq(700)
      end

      it "rejects when insufficient funds" do
        result = account.withdraw(2000)

        expect(result).to eq([:rejected, :insufficient_funds])
        expect(account.balance).to eq(1000)
      end
    end

    describe "recovery" do
      it "restores state from events" do
        account.deposit(1000)
        account.withdraw(300)

        recovered = BankAccount.new("test-account")

        expect(recovered.balance).to eq(700)
      end
    end
  end
end
