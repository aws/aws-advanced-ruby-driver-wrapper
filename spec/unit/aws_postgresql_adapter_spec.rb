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
require 'aws_advanced_ruby_driver_wrapper/active_record/aws_postgresql_adapter'
require 'aws_advanced_ruby_driver_wrapper/errors'

RSpec.describe ActiveRecord::ConnectionAdapters::AwsPostgreSQLAdapter do
  describe '#connect' do
    let(:base_config) do
      { adapter: 'aws_postgresql', host: 'my-cluster.cluster-xyz.us-east-1.rds.amazonaws.com', port: 5432,
        database: 'mydb', username: 'myuser', password: 'secret' }
    end

    # Opens a connection with the given database.yml config and returns the config handed to the client.
    def client_config_for(config)
      client_config = nil
      allow(described_class).to receive(:new_client) do |passed|
        client_config = passed
        raise ActiveRecord::ConnectionNotEstablished, 'stop before connecting'
      end
      expect { described_class.new(config).connect! }.to raise_error(ActiveRecord::ConnectionNotEstablished)
      client_config
    end

    it 'does not pass Active Record-only keys to the client' do
      ar_only = {
        pool: 5, max_connections: 5, min_connections: 1, keepalive: 60, max_age: 900, checkout_timeout: 5,
        idle_timeout: 60, reaping_frequency: 60, connection_retries: 1, retry_deadline: 5, replica: true,
        database_tasks: false, migrations_paths: 'db/cache_migrate', schema_dump: false,
        schema_cache_path: 'db/schema_cache.yml', use_metadata_table: false, statement_limit: 100,
        min_messages: 'warning', insert_returning: true, prepared_statements: true, variables: { timezone: 'UTC' },
        encoding: 'unicode', schema_search_path: 'public', advisory_locks: true, query_cache: 100, timeout: 5000
      }

      expect(client_config_for(base_config.merge(ar_only)).keys).not_to include(*ar_only.keys)
    end

    it 'passes pg connection options, mapping the Active Record user and database keys' do
      config = client_config_for(base_config.merge(sslmode: 'verify-full', connect_timeout: 10, application_name: 'app'))

      expect(config).to include(host: base_config[:host], port: 5432, dbname: 'mydb', user: 'myuser', password: 'secret',
                                sslmode: 'verify-full', connect_timeout: 10, application_name: 'app')
      expect(config.keys).not_to include(:username, :database, :adapter)
    end

    it 'passes wrapper properties and monitoring-prefixed keys' do
      credentials_provider = Object.new
      wrapper_props = {
        wrapper_plugins: 'failover,initial_connection', failover_timeout_sec: 60.0, cluster_id: 'my-cluster',
        aws_credentials_provider: credentials_provider, topology_monitoring_connect_timeout: 5,
        bg_monitoring_connect_timeout: 5
      }

      expect(client_config_for(base_config.merge(wrapper_props))).to include(wrapper_props)
    end
  end

  describe '.new_client' do
    let(:config) { { host: 'my-cluster.cluster-xyz.us-east-1.rds.amazonaws.com', dbname: 'mydb', user: 'myuser' } }

    def connect_failing_with(message, client_config = config)
      allow(AwsAdvancedRubyDriverWrapper::WrapperPgConnection).to receive(:new).and_raise(PG::ConnectionBad, message)
      described_class.new_client(client_config)
    end

    it 'translates a missing database into NoDatabaseError' do
      expect { connect_failing_with('FATAL:  database "mydb" does not exist') }.to raise_error(ActiveRecord::NoDatabaseError)
    end

    it 'translates a failure on the postgres maintenance database into ConnectionNotEstablished' do
      expect { connect_failing_with('FATAL:  database "postgres" does not exist', config.merge(dbname: 'postgres')) }
        .to raise_error(ActiveRecord::ConnectionNotEstablished)
    end

    it 'translates a rejected user into DatabaseConnectionError' do
      expect { connect_failing_with('FATAL:  password authentication failed for user "myuser"') }
        .to raise_error(ActiveRecord::DatabaseConnectionError)
    end

    it 'does not misclassify a pg_hba rejection mentioning the dbname as NoDatabaseError' do
      message = 'FATAL:  pg_hba.conf rejects connection for host "10.0.0.1", user "myuser", database "mydb", no encryption'
      # The message contains the dbname "mydb"; it must still be a credentials error (which is a
      # DatabaseConnectionError), never NoDatabaseError - the two classes are unrelated.
      expect { connect_failing_with(message) }.to raise_error(ActiveRecord::DatabaseConnectionError)
    end

    it 'does not misclassify a PAM authentication failure as NoDatabaseError' do
      expect { connect_failing_with('FATAL:  PAM authentication failed for user "myuser" (database "mydb")') }
        .to raise_error(ActiveRecord::DatabaseConnectionError)
    end

    it 'treats an auth rejection carrying SQLSTATE 28P01 as a connection error, not a missing database' do
      # SQLSTATE drives the classification even if the FATAL text happens to contain the dbname.
      error = PG::ConnectionBad.new('FATAL:  authentication failed, database "mydb"')
      allow(error).to receive(:result).and_return(instance_double(PG::Result, error_field: '28P01'))
      allow(AwsAdvancedRubyDriverWrapper::WrapperPgConnection).to receive(:new).and_raise(error)
      # NoDatabaseError is not a ConnectionNotEstablished, so this assertion also rules it out.
      expect { described_class.new_client(config) }.to raise_error(ActiveRecord::ConnectionNotEstablished)
    end

    it 'translates an unreachable host into DatabaseConnectionError' do
      expect { connect_failing_with("could not translate host name \"#{config[:host]}\" to address") }
        .to raise_error(ActiveRecord::DatabaseConnectionError)
    end

    it 'translates any other pg error into ConnectionNotEstablished' do
      expect { connect_failing_with('server closed the connection unexpectedly') }.to raise_error(ActiveRecord::ConnectionNotEstablished)
    end

    it 'does not translate wrapper errors' do
      error = AwsAdvancedRubyDriverWrapper::Errors::FailoverFailedError.new('no writer')
      allow(AwsAdvancedRubyDriverWrapper::WrapperPgConnection).to receive(:new).and_raise(error)

      expect { described_class.new_client(config) }.to raise_error(error)
    end
  end

  describe '#drop_database' do
    # DROP DATABASE fails while any other session is connected to the database, and the topology monitor
    # keeps connections to the database it was created for after ActiveRecord has disconnected.
    it 'stops the topology monitor and Blue/Green status providers before dropping the database' do
      adapter = described_class.allocate
      wrapper_connection = instance_double(AwsAdvancedRubyDriverWrapper::WrapperPgConnection)
      calls = []
      allow(adapter).to receive(:raw_connection).and_return(wrapper_connection)
      allow(wrapper_connection).to receive(:stop_topology_monitor) { calls << :stop_topology_monitor }
      allow(adapter).to receive(:quote_table_name) { |name| %("#{name}") }
      allow(adapter).to receive(:execute) { |sql| calls << sql }
      allow(AwsAdvancedRubyDriverWrapper::Plugins::BlueGreen::BlueGreenPlugin).to receive(:clean_up_providers) { calls << :stop_blue_green_providers }

      adapter.drop_database('mydb')

      expect(calls).to eq([:stop_topology_monitor, :stop_blue_green_providers, 'DROP DATABASE IF EXISTS "mydb"'])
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

        allow_any_instance_of(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter)
          .to receive(:translate_exception)
          .with(exception, message: message, sql: sql, binds: binds)
          .and_return(parent_result)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to eq(parent_result)
      end
    end

    context 'when exception is a PG query timeout from the wrapper' do
      let(:pool) { instance_double(ActiveRecord::ConnectionAdapters::ConnectionPool) }

      before do
        require 'aws_advanced_ruby_driver_wrapper/driver_dialects/pg_query_timeout_error'
        adapter.instance_variable_set(:@pool, pool)
      end

      # Stock ActiveRecord decides, with no wrapper-specific configuration: a PG::ConnectionBad whose message
      # ends in a newline is a failure after the query was sent, not "never sent".
      it 'is translated by ActiveRecord to ConnectionFailed, not ConnectionNotEstablished' do
        exception = AwsAdvancedRubyDriverWrapper::DriverDialects::PgDriverDialect::QueryTimeoutError.new(5)

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)
        expect(result).to be_a(ActiveRecord::ConnectionFailed)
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

    # Raised by the wrapper when something still bound to the replaced physical connection is used. It is
    # flagged so a path that skipped the failover translation still forgets the stale prepared statements.
    context 'when exception is a stale-connection error from the wrapper' do
      let(:exception) do
        AwsAdvancedRubyDriverWrapper::Errors::AwsError.new('Method invoked against old connection: x',
                                                           needs_reconfiguration: true)
      end

      it 'forgets the prepared statements, reconfigures, and returns the original exception' do
        calls = []
        allow(adapter).to receive(:clear_cache!) { |**kwargs| calls << [:clear_cache!, kwargs] }
        allow(adapter).to receive(:configure_connection) { calls << [:configure_connection] }

        result = adapter.translate_exception(exception, message: message, sql: sql, binds: binds)

        expect(result).to equal(exception)
        expect(calls).to eq([[:clear_cache!, { new_connection: true }], [:configure_connection]])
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

  # ActiveRecord probes (#active?) and resets (#reset!) the raw connection directly, outside
  # with_raw_connection, so a failover the wrapper raises there never reaches translate_exception and the
  # statements prepared on the replaced physical connection stay cached. The adapter translates it itself:
  # #active? answers true after a successful failover, and #reset! finishes the reset on the new connection.
  # These run ActiveRecord's own #active? and #reset! against a raw connection that raises as the wrapper does.
  describe 'failover raised outside with_raw_connection' do
    let(:errors) { AwsAdvancedRubyDriverWrapper::Errors }
    let(:adapter) { described_class.allocate }
    let(:raw_connection) { double('raw_connection', transaction_status: PG::PQTRANS_IDLE) }
    let(:calls) { [] }

    before do
      adapter.instance_variable_set(:@lock, Monitor.new)
      adapter.instance_variable_set(:@raw_connection, raw_connection)
      adapter.instance_variable_set(:@pool, double('pool'))
      allow(adapter).to receive(:clear_cache!) { |**kwargs| calls << [:clear_cache!, kwargs] }
      allow(adapter).to receive(:configure_connection) { calls << [:configure_connection] }
    end

    describe '#active?' do
      def probe_raises(error)
        allow(raw_connection).to receive(:query).with(';').and_raise(error)
      end

      it 'is true, and forgets nothing, when the probe succeeds' do
        allow(raw_connection).to receive(:query).with(';').and_return(double('result'))

        expect(adapter.active?).to be true
        expect(calls).to be_empty
      end

      it 'is false without probing once the connection is known to be broken' do
        adapter.instance_variable_set(:@connection_broken, true)
        expect(raw_connection).not_to receive(:query)

        expect(adapter.active?).to be false
      end

      it 'forgets prepared statements, reconfigures, and is true when a failover succeeded' do
        probe_raises(errors::FailoverSuccessError.new)

        expect(adapter.active?).to be true
        expect(calls).to eq([[:clear_cache!, { new_connection: true }], [:configure_connection]])
      end

      context 'when a TransactionStateUnknownError is raised' do
        before { probe_raises(error) }

        let(:error) { errors::TransactionStateUnknownError.new }

        it 're-raises it unchanged, after reconfiguring, when an ActiveRecord transaction is open' do
          allow(adapter).to receive(:transaction_open?).and_return(true)

          expect { adapter.active? }.to(raise_error { |raised| expect(raised).to equal(error) })
          expect(calls).to eq([[:clear_cache!, { new_connection: true }], [:configure_connection]])
        end

        it 'is false, after reconfiguring, when no transaction is open' do
          allow(adapter).to receive(:transaction_open?).and_return(false)

          expect(adapter.active?).to be false
          expect(calls).to eq([[:clear_cache!, { new_connection: true }], [:configure_connection]])
        end
      end

      it 'marks the connection broken, without reconfiguring it, and reports it unusable when failover failed' do
        probe_raises(errors::FailoverFailedError.new(''))

        expect(adapter.active?).to be false
        expect(adapter.instance_variable_get(:@connection_broken)).to be true
        expect(calls).to be_empty
      end

      it 'forgets prepared statements, reconfigures, and is true when the lifetime plugin replaced the connection' do
        probe_raises(errors::ConnectionLifetimeSuccessError.new)

        expect(adapter.active?).to be true
        expect(calls).to eq([[:clear_cache!, { new_connection: true }], [:configure_connection]])
      end

      [AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeExpiredError,
       AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeFailedError].each do |error_class|
        it "marks the connection broken and reports it unusable on a #{error_class.name.split('::').last}" do
          probe_raises(error_class.new)

          expect(adapter.active?).to be false
          expect(adapter.instance_variable_get(:@connection_broken)).to be true
          expect(calls).to be_empty
        end
      end

      it 'does not swallow any other wrapper error, and does not reconfigure' do
        error = errors::AwsError.new('boom')
        probe_raises(error)

        expect { adapter.active? }.to raise_error(error)
        expect(calls).to be_empty
      end

      it 'is false for a driver error, which ActiveRecord already handles, without reconfiguring' do
        probe_raises(PG::ConnectionBad.new('gone'))

        expect(adapter.active?).to be false
        expect(calls).to be_empty
      end

      it 'does not swallow an error that is not a driver or wrapper error' do
        probe_raises(RuntimeError.new('unrelated'))

        expect { adapter.active? }.to raise_error(RuntimeError, 'unrelated')
        expect(calls).to be_empty
      end
    end

    describe 'the checkout path (with_raw_connection -> verify! -> active?)' do
      it 'clears the cache once and then runs a non-retryable statement on the new connection' do
        adapter.instance_variable_set(:@verified, nil)
        allow(adapter).to receive_messages(reconnect_can_restore_state?: true, seconds_since_last_activity: nil,
                                           connection_retries: 0, retry_deadline: nil)
        allow(raw_connection).to receive(:query).with(';').and_raise(errors::FailoverSuccessError.new)

        result = adapter.send(:with_raw_connection, allow_retry: false, materialize_transactions: false) { :ran }

        expect(result).to eq(:ran)
        expect(calls).to eq([[:clear_cache!, { new_connection: true }], [:configure_connection]])
        expect(adapter.instance_variable_get(:@verified)).to be true
      end
    end

    describe 'a statement on a connection the lifetime plugin closed' do
      it 'raises the translated error and leaves the connection unverified, so it is replaced before reuse' do
        adapter.instance_variable_set(:@verified, true)
        allow(adapter).to receive_messages(reconnect_can_restore_state?: true, connection_retries: 0, retry_deadline: nil)
        # ActiveRecord asks a closed PG::Connection for its transaction status while handling the error.
        allow(raw_connection).to receive(:transaction_status).and_raise(PG::ConnectionBad.new('connection is closed'))

        expect do
          adapter.send(:with_raw_connection, allow_retry: false, materialize_transactions: false) do
            raise errors::ConnectionLifetimeExpiredError
          end
        end.to raise_error(ActiveRecord::ConnectionFailed)
        expect(adapter.instance_variable_get(:@verified)).to be false
        expect(adapter.active?).to be false
      end
    end

    describe '#reset!' do
      # Raises on the first DISCARD ALL, as the wrapper does when it fails over, and succeeds on the second.
      def discard_all_fails_once_with(error)
        attempts = 0
        allow(raw_connection).to receive(:query).with('DISCARD ALL') do
          attempts += 1
          calls << [:discard_all]
          raise error if error && attempts == 1
        end
      end

      it 'resets once when nothing is raised' do
        discard_all_fails_once_with(nil)

        adapter.reset!

        expect(calls.count([:discard_all])).to eq(1)
      end

      [AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError,
       AwsAdvancedRubyDriverWrapper::Errors::TransactionStateUnknownError,
       AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeSuccessError].each do |error_class|
        it "finishes the reset on the new connection instead of raising a #{error_class.name.split('::').last}" do
          discard_all_fails_once_with(error_class.new)

          expect { adapter.reset! }.not_to raise_error
          expect(calls.count([:discard_all])).to eq(2)
          expect(calls.last).to eq([:configure_connection])
        end
      end

      it 'raises the translated connection error, not the wrapper error, when failover failed' do
        discard_all_fails_once_with(errors::FailoverFailedError.new(''))

        expect { adapter.reset! }.to raise_error(ActiveRecord::ConnectionFailed)
        expect(adapter.instance_variable_get(:@connection_broken)).to be true
        expect(calls).to eq([[:discard_all]])
      end

      [AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeExpiredError,
       AwsAdvancedRubyDriverWrapper::Errors::ConnectionLifetimeFailedError].each do |error_class|
        it "raises the translated connection error on a #{error_class.name.split('::').last}" do
          discard_all_fails_once_with(error_class.new)

          expect { adapter.reset! }.to raise_error(ActiveRecord::ConnectionFailed)
          expect(adapter.instance_variable_get(:@connection_broken)).to be true
          expect(calls).to eq([[:discard_all]])
        end
      end

      it 'raises any other wrapper error unchanged, without reconfiguring' do
        error = errors::AwsError.new('boom')
        discard_all_fails_once_with(error)

        expect { adapter.reset! }.to raise_error(error)
        expect(calls).to eq([[:discard_all]])
      end

      it 'does not swallow an error that is not a wrapper error' do
        discard_all_fails_once_with(RuntimeError.new('unrelated'))

        expect { adapter.reset! }.to raise_error(RuntimeError, 'unrelated')
        expect(calls).to eq([[:discard_all]])
      end
    end
  end

  describe '#adapter_name' do
    it 'reports the underlying PostgreSQL adapter name' do
      # Migration compatibility shims and other Rails internals gate PostgreSQL behavior on
      # `adapter_name == "PostgreSQL"`, so the wrapper must answer as PostgreSQL.
      expect(described_class.allocate.adapter_name).to eq('PostgreSQL')
    end
  end

  describe 'PostgreSQL type registry resolution' do
    # The wrapped adapter resolves types through the :aws_postgresql -> :postgresql alias applied in
    # the registry's register/lookup (type_adapter_alias.rb). A direct lookup under the wrapper's own
    # adapter name must resolve, since that is what the registry sees. These guard against a Rails
    # internals change silently making `attribute :x, :interval` or array/range columns raise
    # "Unknown type".
    it 'resolves a PostgreSQL OID type (:interval) under aws_postgresql' do
      expect(ActiveRecord::Type.lookup(:interval, adapter: :aws_postgresql))
        .to be_a(ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Interval)
    end

    it 'resolves the array modifier under aws_postgresql' do
      expect(ActiveRecord::Type.lookup(:integer, adapter: :aws_postgresql, array: true))
        .to be_a(ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Array)
    end

    it 'resolves the range modifier under aws_postgresql' do
      expect(ActiveRecord::Type.lookup(:integer, adapter: :aws_postgresql, range: true))
        .to be_a(ActiveRecord::ConnectionAdapters::PostgreSQL::OID::Range)
    end

    it 'resolves a type registered for :aws_postgresql under either adapter name' do
      # The registry alias rewrites an explicit :aws_postgresql registration to :postgresql, so it
      # resolves whether looked up under the wrapper name or the parent name. Guards the register half.
      ActiveRecord::Type.register(:aws_oid_types_spec_custom, adapter: :aws_postgresql) { |*_| :resolved }
      expect(ActiveRecord::Type.lookup(:aws_oid_types_spec_custom, adapter: :aws_postgresql)).to eq(:resolved)
      expect(ActiveRecord::Type.lookup(:aws_oid_types_spec_custom, adapter: :postgresql)).to eq(:resolved)
    end
  end

  describe '.native_database_types' do
    # The wrapper delegates to PostgreSQLAdapter but re-applies its OWN datetime_type, which the
    # parent would otherwise ignore (it reads its own). Guards the timestamptz legacy-migration path.
    around do |example|
      previous = described_class.datetime_type
      example.run
    ensure
      described_class.datetime_type = previous
    end

    it 'honors this adapter\'s datetime_type for the :datetime mapping' do
      described_class.datetime_type = :timestamptz
      expect(described_class.native_database_types[:datetime]).to eq(name: 'timestamptz')
    end

    it 'maps :datetime to timestamp by default' do
      described_class.datetime_type = :timestamp
      expect(described_class.native_database_types[:datetime]).to eq(name: 'timestamp')
    end
  end
end
