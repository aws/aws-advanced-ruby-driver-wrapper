# frozen_string_literal: true

#  Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
#
#  Licensed under the Apache License, Version 2.0 (the "License").
#  You may not use this file except in compliance with the License.
#  You may obtain a copy of the License at
#
#  http://www.apache.org/licenses/LICENSE-2.0
#
#  Unless required by applicable law or agreed to in writing, software
#  distributed under the License is distributed on an "AS IS" BASIS,
#  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
#  See the License for the specific language governing permissions and
#  limitations under the License.

require 'aws_advanced_ruby_driver_wrapper/active_record/aws_postgresql_adapter'
require 'aws_advanced_ruby_driver_wrapper/active_record/aws_mysql2_adapter'
require 'aws_advanced_ruby_driver_wrapper/active_record/aws_trilogy_adapter'

# Runs ActiveRecord's own with_raw_connection retry loop against a statement that raises as the wrapper does.
RSpec.describe ActiveRecord::ConnectionAdapters::AwsRetryableQueryErrors do
  errors = AwsAdvancedRubyDriverWrapper::Errors

  [ActiveRecord::ConnectionAdapters::AwsPostgreSQLAdapter,
   ActiveRecord::ConnectionAdapters::AwsMysql2Adapter,
   ActiveRecord::ConnectionAdapters::AwsTrilogyAdapter].each do |adapter_class|
    describe adapter_class.name.split('::').last do
      let(:adapter) { adapter_class.allocate }
      let(:raw_connection) { double('raw_connection', transaction_status: PG::PQTRANS_IDLE) }
      let(:calls) { [] }

      before do
        adapter.instance_variable_set(:@lock, Monitor.new)
        adapter.instance_variable_set(:@raw_connection, raw_connection)
        adapter.instance_variable_set(:@pool, double('pool'))
        adapter.instance_variable_set(:@verified, true)
        adapter.instance_variable_set(:@transaction_manager, ActiveRecord::ConnectionAdapters::TransactionManager.new(adapter))
        adapter.instance_variable_set(:@raw_connection_dirty, false)
        allow(adapter).to receive_messages(connection_retries: 1, retry_deadline: nil)
        # The transaction statements ActiveRecord sends while materializing transactions.
        allow(adapter).to receive(:begin_db_transaction)
        allow(adapter).to receive(:begin_isolated_db_transaction)
        allow(adapter).to receive(:create_savepoint)
        allow(adapter).to receive(:backoff)
        allow(adapter).to receive(:clear_cache!) { calls << :clear_cache! }
        allow(adapter).to receive(:configure_connection) { calls << :configure_connection }
      end

      # Runs a statement that raises the error on its first attempt and returns :ran on any later one.
      def run_statement(error, allow_retry:)
        attempts = 0
        adapter.send(:with_raw_connection, allow_retry: allow_retry, materialize_transactions: false) do
          attempts += 1
          calls << :statement
          raise error if attempts == 1

          :ran
        end
      end

      [errors::FailoverSuccessError, errors::ConnectionLifetimeSuccessError].each do |error_class|
        error_name = error_class.name.split('::').last

        it "re-runs a retryable statement on the new connection after a #{error_name}" do
          expect(run_statement(error_class.new, allow_retry: true)).to eq(:ran)
          expect(calls).to eq(%i[statement clear_cache! configure_connection statement])
          expect(adapter.instance_variable_get(:@verified)).to be true
        end

        it "raises a #{error_name} for a statement not marked retryable, leaving the connection verified" do
          expect { run_statement(error_class.new, allow_retry: false) }.to raise_error(error_class)
          expect(calls).to eq(%i[statement clear_cache! configure_connection])
          expect(adapter.instance_variable_get(:@verified)).to be true
        end

        it "raises a #{error_name} without re-running once the application has used the raw connection directly" do
          adapter.raw_connection

          expect { run_statement(error_class.new, allow_retry: true) }.to raise_error(error_class)
          expect(calls).to eq(%i[statement clear_cache! configure_connection])
        end

        it "re-runs the BEGIN of a transaction ActiveRecord has not begun yet after a #{error_name}" do
          adapter.transaction_manager.begin_transaction

          expect(run_statement(error_class.new, allow_retry: true)).to eq(:ran)
          expect(calls).to eq(%i[statement clear_cache! configure_connection statement])
        end

        it "raises a #{error_name} without re-running when ActiveRecord has begun a transaction" do
          adapter.transaction_manager.begin_transaction(_lazy: false)

          expect { run_statement(error_class.new, allow_retry: true) }.to raise_error(error_class)
          expect(calls).to eq(%i[statement clear_cache! configure_connection])
          expect(adapter.instance_variable_get(:@verified)).to be false
        end

        it "raises a #{error_name} without re-running when a savepoint not yet created sits on a begun transaction" do
          adapter.transaction_manager.begin_transaction(_lazy: false).dirty!
          adapter.transaction_manager.begin_transaction(joinable: false)
          expect(adapter.current_transaction.materialized?).to be false

          expect { run_statement(error_class.new, allow_retry: true) }.to raise_error(error_class)
          expect(calls).to eq(%i[statement clear_cache! configure_connection])
        end

        it "raises a #{error_name} without re-running when no transaction is begun but two are stacked" do
          adapter.transaction_manager.begin_transaction
          adapter.transaction_manager.begin_transaction(joinable: false)

          expect { run_statement(error_class.new, allow_retry: true) }.to raise_error(error_class)
          expect(calls).to eq(%i[statement clear_cache! configure_connection])
        end

        # The isolation level may have been set by a statement of its own on the old connection.
        it "raises a #{error_name} without re-running the BEGIN of a transaction with an isolation level" do
          adapter.transaction_manager.begin_transaction(isolation: :serializable)

          expect { run_statement(error_class.new, allow_retry: true) }.to raise_error(error_class)
          expect(calls).to eq(%i[statement clear_cache! configure_connection])
        end

        it "raises a #{error_name} without re-running when the transaction was invalidated" do
          adapter.transaction_manager.begin_transaction.invalidate!

          expect { run_statement(error_class.new, allow_retry: true) }.to raise_error(error_class)
          expect(calls).to eq(%i[statement clear_cache! configure_connection])
        end
      end

      it 'raises a TransactionStateUnknownError without re-running, even for a retryable statement' do
        expect { run_statement(errors::TransactionStateUnknownError.new, allow_retry: true) }
          .to raise_error(errors::TransactionStateUnknownError)
        expect(calls).to eq(%i[statement clear_cache! configure_connection])
        expect(adapter.instance_variable_get(:@verified)).to be false
      end

      it 'raises a FailoverFailedError without re-running, even for a retryable statement' do
        allow(adapter).to receive(:reconnect_can_restore_state?).and_return(false)

        expect { run_statement(errors::FailoverFailedError.new(''), allow_retry: true) }
          .to raise_error(ActiveRecord::ConnectionFailed)
        expect(calls).to eq(%i[statement])
      end
    end
  end
end
