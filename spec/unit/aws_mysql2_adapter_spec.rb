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

require_relative '../spec_helper'
require 'aws_advanced_ruby_driver_wrapper/active_record/aws_mysql2_adapter'
require 'aws_advanced_ruby_driver_wrapper/errors'

RSpec.describe ActiveRecord::ConnectionAdapters::AwsMysql2Adapter do
  describe '.new_client' do
    let(:config) do
      { host: 'my-cluster.cluster-xyz.us-east-1.rds.amazonaws.com', database: 'mydb', username: 'myuser', password: 'secret' }
    end

    it 'passes the mysql2 client options that ActiveRecord sets' do
      client_options = { encoding: 'utf8mb4', socket: '/tmp/mysql.sock', flags: Mysql2::Client::FOUND_ROWS, reconnect: false }
      allow(AwsAdvancedRubyDriverWrapper::WrapperMysql2Client).to receive(:new)

      described_class.new_client(config.merge(client_options))

      expect(AwsAdvancedRubyDriverWrapper::WrapperMysql2Client).to have_received(:new).with(hash_including(client_options))
    end

    it 'passes the config through unchanged, as the parent adapter does' do
      full_config = config.merge(adapter: 'aws_mysql2', pool: 5, max_connections: 5, replica: true,
                                 variables: { sql_mode: 'STRICT_ALL_TABLES' }, wrapper_plugins: 'failover')
      allow(AwsAdvancedRubyDriverWrapper::WrapperMysql2Client).to receive(:new)

      described_class.new_client(full_config)

      expect(AwsAdvancedRubyDriverWrapper::WrapperMysql2Client).to have_received(:new).with(**full_config)
    end

    it 'keeps the FOUND_ROWS flag the adapter adds when connecting' do
      passed = nil
      allow(AwsAdvancedRubyDriverWrapper::WrapperMysql2Client).to receive(:new) do |**options|
        passed = options
        raise Mysql2::Error.new('stop before connecting', nil, 2003)
      end

      expect { described_class.new(config.merge(adapter: 'aws_mysql2')).connect! }.to raise_error(ActiveRecord::ActiveRecordError)
      expect(passed[:flags] & Mysql2::Client::FOUND_ROWS).to eq(Mysql2::Client::FOUND_ROWS)
    end

    {
      1049 => ActiveRecord::NoDatabaseError,
      1044 => ActiveRecord::DatabaseConnectionError,
      1045 => ActiveRecord::DatabaseConnectionError,
      2003 => ActiveRecord::DatabaseConnectionError,
      2005 => ActiveRecord::DatabaseConnectionError,
      1040 => ActiveRecord::ConnectionNotEstablished
    }.each do |error_number, translated|
      it "translates MySQL error #{error_number} into #{translated}" do
        allow(AwsAdvancedRubyDriverWrapper::WrapperMysql2Client).to receive(:new)
          .and_raise(Mysql2::Error.new('connect failed', nil, error_number))

        expect { described_class.new_client(config) }.to raise_error(translated)
      end
    end

    it 'does not translate wrapper errors' do
      error = AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError.new('no writer')
      allow(AwsAdvancedRubyDriverWrapper::WrapperMysql2Client).to receive(:new).and_raise(error)

      expect { described_class.new_client(config) }.to raise_error(error)
    end
  end

  # Unlike PostgreSQL, a failover cannot escape these: ping is not run through the failover plugin, so a
  # dead connection makes ActiveRecord's own #active? false, and it reconnects with an empty statement cache.
  describe '#active?' do
    it 'is false, so ActiveRecord reconnects, when ping fails on a dead connection' do
      adapter = described_class.allocate
      adapter.instance_variable_set(:@lock, Monitor.new)
      adapter.instance_variable_set(:@raw_connection, double('raw_connection', closed?: false, ping: false))

      expect(adapter.active?).to be false
    end
  end

  # reset! is ActiveRecord's reconnect!, which builds a new connection and statement cache instead of
  # running statements on the old one, so it needs no failover handling here, unlike PostgreSQL's.
  describe '#reset!' do
    it 'is the inherited reconnect!, not a probe of the raw connection' do
      reset = described_class.instance_method(:reset!)

      expect(reset.original_name).to eq(:reconnect!)
      expect(reset.owner).not_to eq(described_class)
    end
  end

  describe '#translate_exception' do
    let(:adapter) { described_class.allocate }
    let(:sql) { 'SELECT 1' }
    let(:binds) { [] }
    let(:message) { 'test error message' }

    context 'when exception is not an AwsError' do
      it 'returns the result of super (parent translate_exception)' do
        exception = StandardError.new('some non-aws error')
        parent_result = ActiveRecord::StatementInvalid.new(message, sql: sql, binds: binds)

        allow_any_instance_of(ActiveRecord::ConnectionAdapters::Mysql2Adapter)
          .to receive(:translate_exception)
          .with(exception, message: message, sql: sql, binds: binds)
          .and_return(parent_result)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to eq(parent_result)
      end
    end

    context 'when exception is a FailoverSuccessError' do
      it 'returns the original exception and reconfigures the connection' do
        exception = AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError.new
        allow(adapter).to receive(:configure_connection)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to eq(exception)
        expect(adapter).to have_received(:configure_connection)
      end
    end

    context 'when exception is a TransactionStateUnknownError' do
      it 'returns the original exception and reconfigures the connection' do
        exception = AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError.new
        allow(adapter).to receive(:configure_connection)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to eq(exception)
        expect(adapter).to have_received(:configure_connection)
      end
    end

    # The wrapper reconnects the same connection object to a new physical connection, so statements
    # ActiveRecord prepared on the old one no longer exist and must be forgotten before reuse.
    reconfiguring_errors = [AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError,
                            AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError,
                            AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeSuccessError]
    reconfiguring_errors.each do |error_class|
      context "when exception is a #{error_class.name.split('::').last} and statements were prepared" do
        it 'forgets the prepared statements before reconfiguring the connection' do
          calls = []
          allow(adapter).to receive(:clear_cache!) { |**kwargs| calls << [:clear_cache!, kwargs] }
          allow(adapter).to receive(:configure_connection) { calls << [:configure_connection] }

          exception = error_class.new

          expect(adapter.translate_exception(exception, message: message, sql: sql, binds: binds)).to equal(exception)
          expect(calls).to eq([[:clear_cache!, { new_connection: true }], [:configure_connection]])
        end
      end
    end

    context 'when exception is a FailoverFailedError' do
      it 'returns a connection error and sets connection_broken' do
        exception = AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError.new('')
        pool = double('pool')
        adapter.instance_variable_set(:@pool, pool)
        allow(adapter).to receive(:configure_connection)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to be_a(ActiveRecord::ConnectionFailed)
        expect(adapter.instance_variable_get(:@connection_broken)).to be true
        # There is no usable connection to reconfigure when failover failed.
        expect(adapter).not_to have_received(:configure_connection)
      end
    end

    # The connection_lifetime plugin closed the connection, or could not replace it.
    [AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeExpiredError,
     AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeFailedError].each do |error_class|
      context "when exception is a #{error_class.name.split('::').last}" do
        it 'returns a connection error and sets connection_broken' do
          adapter.instance_variable_set(:@pool, double('pool'))
          allow(adapter).to receive(:configure_connection)

          result = adapter.translate_exception(error_class.new, message: message, sql: sql, binds: binds)
          expect(result).to be_a(ActiveRecord::ConnectionFailed)
          expect(adapter.instance_variable_get(:@connection_broken)).to be true
          expect(adapter).not_to have_received(:configure_connection)
        end
      end
    end

    context 'when exception is a generic AwsError that marks the connection broken' do
      it 'returns a connection error and sets connection_broken' do
        adapter.instance_variable_set(:@pool, double('pool'))
        allow(adapter).to receive(:configure_connection)
        exception = AwsAdvancedRubyDriverWrapper::Errors::AwsError.new('broken', connection_broken: true)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to be_a(ActiveRecord::ConnectionFailed)
        expect(adapter.instance_variable_get(:@connection_broken)).to be true
        expect(adapter).not_to have_received(:configure_connection)
      end
    end

    context 'when exception is a generic AwsError' do
      it 'returns the original exception unchanged' do
        exception = AwsAdvancedRubyDriverWrapper::Errors::AwsError.new('generic aws error')
        allow(adapter).to receive(:configure_connection)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to eq(exception)
        expect(adapter).not_to have_received(:configure_connection)
      end
    end
  end

  describe '#adapter_name' do
    it 'reports the underlying Mysql2 adapter name' do
      expect(described_class.allocate.adapter_name).to eq('Mysql2')
    end
  end

  describe 'MySQL type registry resolution' do
    # The wrapped adapter resolves types through the :aws_mysql2 -> :mysql2 alias applied in the
    # registry's register/lookup (type_adapter_alias.rb). Mysql2Adapter registers :unsigned_integer
    # under adapter: :mysql2; this guards against that resolution silently breaking for the wrapper.
    it 'resolves a Mysql2 type (:unsigned_integer) under aws_mysql2' do
      expect(ActiveRecord::Type.lookup(:unsigned_integer, adapter: :aws_mysql2))
        .to be_a(ActiveRecord::Type::UnsignedInteger)
    end
  end
end
