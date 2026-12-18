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

require 'aws_advanced_ruby_driver_wrapper/driver_dialects/mysql2_driver_dialect'
require 'aws_advanced_ruby_driver_wrapper/mysql'
require 'aws_advanced_ruby_driver_wrapper/host/host_info'

require 'concurrent'

RSpec.describe AwsAdvancedRubyDriverWrapper::DriverDialects::Mysql2DriverDialect do
  subject(:dialect) { described_class.new }

  let(:connection) { instance_double('Mysql2::Client', closed?: false) }
  let(:host_info) { AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'db.example.com', port: 3306) }
  let(:config) do
    Concurrent::Map.new.tap do |m|
      m[:database] = 'testdb'
      m[:username] = 'user'
    end
  end

  describe '#database_engine' do
    it 'is MySQL' do
      expect(dialect.database_engine).to eq(:mysql)
    end
  end

  describe '#connect' do
    it 'calls Mysql2::Client.new with prepared config' do
      stub_const('Mysql2::Client', Class.new { def initialize(**_opts); end })
      expected = { database: 'testdb', username: 'user', host: 'db.example.com', port: 3306 }
      expect(Mysql2::Client).to receive(:new).with(**expected).and_return(connection)
      expect(dialect.connect(host_info, config)).to eq(connection)
    end
  end

  describe '#execute' do
    it 'delegates to connection.query' do
      expect(connection).to receive(:query).with('SELECT 1').and_return(:result)
      expect(dialect.execute(connection, 'SELECT 1')).to eq(:result)
    end

    it 'raises Mysql2::Error when connection is closed' do
      stub_const('Mysql2::Error', Class.new(StandardError))
      allow(connection).to receive(:closed?).and_return(true)
      expect { dialect.execute(connection, 'SELECT 1') }.to raise_error(Mysql2::Error, /not connected/)
    end
  end

  describe '#execute_with_params' do
    let(:stmt) { double('Statement', close: nil) }

    it 'raises Mysql2::Error when connection is closed' do
      stub_const('Mysql2::Error', Class.new(StandardError))
      allow(connection).to receive(:closed?).and_return(true)
      expect { dialect.execute_with_params(connection, 'SELECT ?', [1]) }.to raise_error(Mysql2::Error, /not connected/)
    end

    it 'materializes a result before closing the statement so it survives the close' do
      # A prepared-statement result is bound to the statement handle; if it is not materialized
      # before the handle closes, iterating it raises "Statement handle already closed".
      result_class = stub_const('Mysql2::Result', Class.new { def to_a; end })
      rows = [{ 'present' => 1 }]
      closed = false
      result = result_class.new
      allow(result).to receive(:to_a) do
        raise 'statement already closed' if closed

        rows
      end

      allow(connection).to receive(:prepare).with('SELECT ?').and_return(stmt)
      allow(stmt).to receive(:execute).with(1).and_return(result)
      allow(stmt).to receive(:close) { closed = true }

      expect(dialect.execute_with_params(connection, 'SELECT ?', [1])).to eq(rows)
      expect(stmt).to have_received(:close)
    end

    it 'returns the statement affected-row count for a non-SELECT statement' do
      # mysql2 returns nil from #execute for a non-SELECT; the count must be read off the statement
      # before the handle closes, because the connection-level count is unreadable afterwards.
      stub_const('Mysql2::Result', Class.new)
      allow(connection).to receive(:prepare).with('DELETE FROM t WHERE id = ?').and_return(stmt)
      allow(stmt).to receive(:execute).with(1).and_return(nil)
      allow(stmt).to receive(:affected_rows).and_return(3)
      expect(dialect.execute_with_params(connection, 'DELETE FROM t WHERE id = ?', [1])).to eq(3)
    end
  end

  describe '#ping' do
    it 'returns true on success' do
      allow(connection).to receive(:ping).and_return(true)
      expect(dialect.ping(connection)).to be true
    end

    it 'returns false on error' do
      allow(connection).to receive(:ping).and_raise(StandardError)
      expect(dialect.ping(connection)).to be false
    end
  end

  describe '#executable_comment_version' do
    it 'returns the version the server reports, as MySQL numbers it' do
      allow(connection).to receive(:server_info).and_return({ id: 80_039, version: '8.0.39' })
      expect(dialect.executable_comment_version(connection)).to eq(80_039)
    end

    it 'returns nil when the version cannot be read' do
      allow(connection).to receive(:server_info).and_raise(StandardError, 'closed')
      expect(dialect.executable_comment_version(connection)).to be_nil
    end

    it 'returns nil without a connection' do
      expect(dialect.executable_comment_version(nil)).to be_nil
    end
  end

  describe '#closed?' do
    it 'delegates to connection.closed?' do
      allow(connection).to receive(:closed?).and_return(true)
      expect(dialect.closed?(connection)).to be true
    end
  end

  describe '#abort_connection' do
    it 'calls close' do
      allow(connection).to receive(:closed?).and_return(false)
      expect(connection).to receive(:close)
      dialect.close_connection(connection)
    end

    it 'suppresses errors' do
      allow(connection).to receive(:closed?).and_return(false)
      allow(connection).to receive(:close).and_raise(StandardError)
      expect { dialect.close_connection(connection) }.not_to raise_error
    end
  end

  describe '#close_connection called from several threads' do
    # A stand-in whose close is slow and records overlapping or repeated calls, like a real client would crash on.
    let(:fake_client_class) do
      Class.new do
        attr_reader :close_calls, :max_concurrent

        def initialize
          @closed = false
          @close_calls = 0
          @active = 0
          @max_concurrent = 0
          @counter_lock = Mutex.new
        end

        def closed? = @closed

        def close
          @counter_lock.synchronize do
            @close_calls += 1
            @active += 1
            @max_concurrent = [@max_concurrent, @active].max
          end
          sleep 0.05
          @closed = true
          @counter_lock.synchronize { @active -= 1 }
        end
      end
    end

    it 'closes the connection exactly once and never concurrently' do
      client = fake_client_class.new
      threads = Array.new(8) { Thread.new { dialect.close_connection(client) } }
      threads.each(&:join)

      expect(client.close_calls).to eq(1)
      expect(client.max_concurrent).to eq(1)
    end

    it 'is shared across dialect instances' do
      client = fake_client_class.new
      other = described_class.new
      threads = [dialect, other, dialect, other].map { |d| Thread.new { d.close_connection(client) } }
      threads.each(&:join)

      expect(client.close_calls).to eq(1)
    end

    it 'ignores a connection that is already closed' do
      client = fake_client_class.new
      client.close
      dialect.close_connection(client)

      expect(client.close_calls).to eq(1)
    end
  end

  describe '#with_query_timeout' do
    it 'yields unchanged, since mysql2 bounds reads with read_timeout' do
      expect(dialect.with_query_timeout(double('Connection'), close_on_timeout: true, timeout_sec: 5) { :result }).to eq(:result)
    end
  end

  describe '#abandon_connection' do
    it 'turns off automatic_close instead of closing the connection' do
      allow(connection).to receive(:closed?).and_return(false)
      expect(connection).to receive(:automatic_close=).with(false)
      expect(connection).not_to receive(:close)
      dialect.abandon_connection(connection)
    end
  end

  describe '#sql_state' do
    it 'extracts sql_state from exception' do
      exception = double(sql_state: '42S02')
      expect(dialect.sql_state(exception)).to eq('42S02')
    end

    it 'returns nil for non-mysql errors' do
      expect(dialect.sql_state(StandardError.new)).to be_nil
    end
  end

  describe '#prepare_connect_config' do
    it 'sets host and port from HostInfo' do
      result = dialect.prepare_connect_config(host_info, config)
      expect(result[:host]).to eq('db.example.com')
      expect(result[:port]).to eq(3306)
    end

    it 'omits host when not specified (localhost default)' do
      no_host = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(
        host: AwsAdvancedRubyDriverWrapper::Host::HostInfo::NO_HOST, port: '3306'
      )
      result = dialect.prepare_connect_config(no_host, config)
      expect(result).not_to have_key(:host)
      expect(result[:port]).to eq(3306)
    end

    it 'omits both host and port when neither specified' do
      bare = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new
      result = dialect.prepare_connect_config(bare, config)
      expect(result).not_to have_key(:host)
      expect(result).not_to have_key(:port)
    end

    it 'omits port when not specified' do
      no_port = AwsAdvancedRubyDriverWrapper::Host::HostInfo.new(host: 'db.example.com')
      result = dialect.prepare_connect_config(no_port, config)
      expect(result).not_to have_key(:port)
    end

    it 'does not mutate the original config' do
      original = config.dup
      dialect.prepare_connect_config(host_info, config)
      expect(config.size).to eq(original.size)
      original.each { |k, v| expect(config[k]).to eq(v) }
    end
  end

  describe '#translate_placeholders' do
    it 'leaves the placeholders alone' do
      expect(dialect.translate_placeholders('INSERT INTO t (a, b) VALUES (?, ?)'))
        .to eq('INSERT INTO t (a, b) VALUES (?, ?)')
    end
  end

  describe '#binary_param' do
    it 'passes the raw bytes with binary encoding' do
      param = dialect.binary_param("\x00\xff".b)
      expect(param).to eq("\x00\xff".b)
      expect(param.encoding).to eq(Encoding::BINARY)
    end
  end

  describe '#read_binary' do
    it 'forces the value to binary encoding' do
      value = "\x00\x01".dup.force_encoding(Encoding::UTF_8)
      expect(dialect.read_binary(value).encoding).to eq(Encoding::BINARY)
    end
  end

  describe '#affected_rows' do
    it 'reads the affected row count from the connection for a plain query result' do
      allow(connection).to receive(:affected_rows).and_return(3)
      expect(dialect.affected_rows(connection, nil)).to eq(3)
    end

    it 'uses the prepared-statement count handed back as an Integer' do
      expect(dialect.affected_rows(connection, 5)).to eq(5)
    end
  end

  describe '#insert_returning_id' do
    it 'runs the insert and returns the connection last id' do
      allow(dialect).to receive(:execute_with_params)
      allow(connection).to receive(:last_id).and_return(7)
      expect(dialect.insert_returning_id(connection, 'INSERT INTO t (a) VALUES (?)', ['x'], 'id')).to eq(7)
    end

    it 'is nil when no id was generated' do
      allow(dialect).to receive(:execute_with_params)
      allow(connection).to receive(:last_id).and_return(0)
      expect(dialect.insert_returning_id(connection, 'INSERT INTO t (a) VALUES (?)', ['x'], 'id')).to be_nil
    end
  end

  describe '#upsert_clause' do
    it 'builds an ON DUPLICATE KEY UPDATE clause reading from VALUES()' do
      expect(dialect.upsert_clause(%w[table_name column_name], %w[algorithm key_id]))
        .to eq('ON DUPLICATE KEY UPDATE algorithm = VALUES(algorithm), key_id = VALUES(key_id)')
    end
  end

  describe '#foreign_key_query' do
    it 'reads foreign keys from information_schema with schema and table placeholders' do
      sql = dialect.foreign_key_query
      expect(sql).to include('referenced_table_name IS NOT NULL')
      expect(sql).to include('table_schema = ? AND table_name = ?')
    end
  end

  describe '#equals_operator' do
    it 'uses the plain operator' do
      expect(dialect.equals_operator).to eq('=')
    end
  end

  describe '#reported_in_transaction' do
    it 'returns nil — MySQL has no live transaction status; SQL inference is used' do
      expect(dialect.reported_in_transaction(connection)).to be_nil
    end
  end

  describe '#network_bound_methods' do
    it 'returns a frozen Set' do
      expect(dialect.network_bound_methods).to be_a(Set)
      expect(dialect.network_bound_methods).to be_frozen
    end

    it 'includes CONNECTION_QUERY' do
      expect(dialect.network_bound_methods).to include(AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_QUERY.name)
    end

    it 'excludes CONNECTION_ESCAPE' do
      expect(dialect.network_bound_methods).not_to include(AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_ESCAPE.name)
    end

    # ActiveRecord checks a connection is alive with ping and reconnects when it returns false. If ping were
    # network-bound, failover inside that check would raise a wrapper error out of #active? instead, past the
    # adapter's error translation, and leave the statement cache pointing at the replaced connection.
    it 'excludes CONNECTION_PING, so that a liveness check does not fail over' do
      expect(dialect.network_bound_methods).not_to include(AwsAdvancedRubyDriverWrapper::RubyMethod::CONNECTION_PING.name)
    end

    # A call that is not listed here is handed straight to the driver, which takes it past every
    # plugin. The calls that run a statement or move its results are the ones that must never be
    # missed, so they are checked against the driver itself rather than against a list written out by
    # hand, which is what let async_result go unlisted to begin with.
    it 'covers every mysql2 call that runs a statement or moves its results' do
      wrapper = AwsAdvancedRubyDriverWrapper::WrapperMysql2Client
      # The client's own options, and the info libmysql buffered about the last statement, none of
      # which is a call to the server.
      local = %i[query_options query_info query_info_string]
      statement_calls = Mysql2::Client.instance_methods(false).grep(/query|prepare|result/) - local

      uncovered = statement_calls.reject do |method|
        dialect.network_bound_methods.include?("connection.#{method}") || wrapper.method_defined?(method)
      end

      expect(uncovered).to be_empty
    end

    # A name mysql2 does not answer to is a call the wrapper cannot make and an entry nothing can ever
    # match, which is how the client came to call query_async and more_results. The names inherited
    # from every dialect are left out: reset has no mysql2 counterpart and connect is not a call on a
    # connection at all.
    it 'names a method mysql2 defines for every call it lists of its own' do
      common = AwsAdvancedRubyDriverWrapper::DriverDialects::DriverDialect::COMMON_NETWORK_BOUND_METHODS
      defined_by_mysql2 = [Mysql2::Client, Mysql2::Result, Mysql2::Statement].flat_map(&:instance_methods).to_set

      unanswerable = (dialect.network_bound_methods - common).reject do |entry|
        defined_by_mysql2.include?(entry.split('.', 2).last.to_sym)
      end

      expect(unanswerable).to be_empty
    end

    # A listed call the client neither defines nor names in DYNAMIC_METHODS still reaches the plugins,
    # but as a bare string rather than a MethodInfo, and PluginManager only checks the bounded
    # connection of a MethodInfo. Such a call would be run on whatever connection is current, however
    # long ago the statement it is reading was sent. The names inherited from every dialect are left
    # out, as they are above: reset has no mysql2 counterpart and connect is not a call on a connection.
    it 'is answered by a client method or a DYNAMIC_METHODS entry for every call it lists of its own' do
      wrapper = AwsAdvancedRubyDriverWrapper::WrapperMysql2Client
      common = AwsAdvancedRubyDriverWrapper::DriverDialects::DriverDialect::COMMON_NETWORK_BOUND_METHODS
      listed = (dialect.network_bound_methods - common).select { |entry| entry.start_with?('connection.') }

      unnamed = listed.reject do |entry|
        call = entry.delete_prefix('connection.').to_sym
        wrapper.method_defined?(call, false) || wrapper::DYNAMIC_METHODS.key?(call)
      end

      expect(unnamed).to be_empty
    end
  end

  describe '#query_timeout_property' do
    it 'names read_timeout in the driver props' do
      expect(dialect.query_timeout_property).to eq(%i[driver_props read_timeout])
    end
  end
end
