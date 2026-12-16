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
require 'aws_advanced_ruby_driver_wrapper/mysql'
require 'aws_advanced_ruby_driver_wrapper/driver_dialects/mysql2_driver_dialect'
require 'aws_advanced_ruby_driver_wrapper/services/plugin_manager'
require 'aws_advanced_ruby_driver_wrapper/services/service_container'

# Every call that talks to the server has to reach the plugins under a name mysql2 answers to, and a
# call that can only be made on the connection a statement was sent on has to be refused anywhere
# else.
#
# The SQL a statement was made with is not always among the arguments of the call that a plugin sees
# either: a prepared statement is executed with its parameters alone, and an asynchronous result is
# read by a call of its own. The client publishes it separately, so that a plugin which has to inspect
# the statement can still read it.
RSpec.describe AwsAdvancedRubyDriverWrapper::WrapperMysql2Client do
  let(:mysql_result) { driver_result(Mysql2::Result, 'Mysql2::Result') }
  # A verifying double, so that a call the wrapper makes on a method mysql2 does not define fails
  # here rather than against a real server.
  let(:connection) { instance_double(Mysql2::Client) }
  let(:recorded) { build_recording_container(connection) }
  let(:container) { recorded.first }
  let(:plugin) { recorded.last }
  subject(:client) do
    client = described_class.allocate
    client.instance_variable_set(:@service_container, container)
    client.instance_variable_set(:@async_conn, nil)
    client.instance_variable_set(:@async_sql, nil)
    client.instance_variable_set(:@last_sql, nil)
    # Which methods go through the pipeline is the dialect's answer, and it is memoized here, so it is
    # set rather than reached for through a service container that is not connected to anything.
    client.instance_variable_set(
      :@network_bound_methods, AwsAdvancedRubyDriverWrapper::DriverDialects::Mysql2DriverDialect::NETWORK_BOUND_METHODS
    )
    client
  end

  describe '.new' do
    let(:parser) { AwsAdvancedRubyDriverWrapper::Utils::ConnectionConfigParser }

    before do
      allow(parser).to receive(:parse).and_raise('stop')
    end

    # Mysql2::Client.new takes its options as one hash, so the wrapper takes them the same way.
    it 'takes its options as a hash, as Mysql2::Client.new does' do
      expect { described_class.new({ host: 'db.example.com', wrapper_plugins: 'failover' }) }.to raise_error('stop')

      expect(parser).to have_received(:parse).with(:mysql2, host: 'db.example.com', wrapper_plugins: 'failover')
    end

    it 'also takes them as keyword arguments' do
      expect { described_class.new(host: 'db.example.com', port: 3306) }.to raise_error('stop')

      expect(parser).to have_received(:parse).with(:mysql2, host: 'db.example.com', port: 3306)
    end

    it 'merges a hash with keyword arguments, the keywords winning' do
      expect { described_class.new({ host: 'from-hash', port: 3306 }, host: 'from-keyword') }.to raise_error('stop')

      expect(parser).to have_received(:parse).with(:mysql2, host: 'from-keyword', port: 3306)
    end

    # mysql2 symbolizes the keys of the hash it is given, so string keys name the same options.
    it 'takes string keys in the hash as the options they name' do
      expect { described_class.new({ 'host' => 'db.example.com', 'port' => 3306 }) }.to raise_error('stop')

      expect(parser).to have_received(:parse).with(:mysql2, host: 'db.example.com', port: 3306)
    end

    it 'lets a keyword win over the same option given as a string key in the hash' do
      expect { described_class.new({ 'host' => 'from-hash' }, host: 'from-keyword') }.to raise_error('stop')

      expect(parser).to have_received(:parse).with(:mysql2, host: 'from-keyword')
    end

    it 'lets a keyword given with a string key win over the same option in the hash' do
      expect { described_class.new({ host: 'from-hash' }, 'host' => 'from-keyword') }.to raise_error('stop')

      expect(parser).to have_received(:parse).with(:mysql2, host: 'from-keyword')
    end

    it 'passes nothing on when it is given no options' do
      expect { described_class.new }.to raise_error('stop')

      expect(parser).to have_received(:parse).with(:mysql2)
    end

    it 'refuses options that are not a hash' do
      expect { described_class.new('mysql2://db.example.com/mydb') }
        .to raise_error(ArgumentError, /options must be a Hash, got String/)
      expect(parser).not_to have_received(:parse)
    end

    it 'refuses nil options' do
      expect { described_class.new(nil) }.to raise_error(ArgumentError, /options must be a Hash, got NilClass/)
      expect(parser).not_to have_received(:parse)
    end
  end

  # The options the client connects with are the ones the parser makes of the merged hash and keywords.
  describe '.new with the real parser' do
    it 'connects with the keyword over the hash, whichever kind of key either uses' do
      config = nil
      allow(AwsAdvancedRubyDriverWrapper::Services::ServiceUtility).to receive(:create_standard_container) do |c, **|
        config = c
        raise 'stop'
      end

      expect do
        described_class.new({ 'host' => 'from-hash', port: 3306, 'username' => 'admin' }, 'host' => 'from-keyword')
      end.to raise_error('stop')

      expect(%i[host port username].map { |key| config.driver_props[key] }).to eq(%w[from-keyword 3306 admin])
    end
  end

  describe '#query' do
    it 'publishes the SQL it was called with' do
      allow(connection).to receive(:query).and_return(mysql_result)
      client.query('SELECT ssn FROM users')

      expect(plugin.sql_for('connection.query')).to eq(['SELECT ssn FROM users'])
    end

    # The rows are read after the call that produced them has returned, so the result has to carry
    # the statement's SQL with it.
    it 'hands the SQL to the result it returns' do
      allow(connection).to receive(:query).and_return(mysql_result)
      allow(mysql_result).to receive(:to_a).and_return([])

      client.query('SELECT ssn FROM users').to_a

      expect(plugin.sql_for('result.to_a')).to eq(['SELECT ssn FROM users'])
    end

    # mysql2 converts the SQL to the connection's encoding itself, so it is sent as the application
    # wrote it, while plugins read it as UTF-8.
    it 'publishes SQL that is not UTF-8 as UTF-8' do
      sql = "SELECT 'grün'".encode('UTF-16BE')
      allow(connection).to receive(:query).and_return(mysql_result)

      client.query(sql)

      expect(plugin.sql_for('connection.query')).to eq(["SELECT 'grün'"])
      expect(connection).to have_received(:query).with(equal(sql), anything)
    end
  end

  describe '#prepare' do
    it 'publishes the SQL it was called with' do
      allow(connection).to receive(:prepare).and_return(instance_double(Mysql2::Statement))
      client.prepare('INSERT INTO users (name, ssn) VALUES (?, ?)')

      expect(plugin.sql_for('connection.prepare')).to eq(['INSERT INTO users (name, ssn) VALUES (?, ?)'])
    end

    # This is the whole reason the SQL is remembered: execute is called with parameters alone.
    it 'hands the SQL to the statement it returns' do
      mysql_stmt = instance_double(Mysql2::Statement)
      allow(connection).to receive(:prepare).and_return(mysql_stmt)
      allow(mysql_stmt).to receive(:execute).and_return(mysql_result)

      client.prepare('INSERT INTO users (name, ssn) VALUES (?, ?)').execute('Jo', '123-45-6789')

      expect(plugin.sql_for('statement.execute')).to eq(['INSERT INTO users (name, ssn) VALUES (?, ?)'])
    end

    # A statement is executed any number of times, so the SQL it hands on is converted once, when it is
    # prepared, rather than on every execution.
    it 'converts SQL that is not UTF-8 once, however many times the statement is executed' do
      sql = 'INSERT INTO users (name) VALUES (?)'.encode('UTF-16LE')
      mysql_stmt = instance_double(Mysql2::Statement)
      allow(connection).to receive(:prepare).and_return(mysql_stmt)
      allow(mysql_stmt).to receive(:execute).and_return(mysql_result)
      allow(AwsAdvancedRubyDriverWrapper::Utils::SqlEncoding).to receive(:inspectable).and_call_original

      statement = client.prepare(sql)
      3.times { statement.execute('Jo') }

      expect(AwsAdvancedRubyDriverWrapper::Utils::SqlEncoding).to have_received(:inspectable).with(sql).once
      expect(plugin.sql_for('statement.execute')).to eq(['INSERT INTO users (name) VALUES (?)'] * 3)
      expect(connection).to have_received(:prepare).with(equal(sql))
    end
  end

  # mysql2 has no query_async: a statement is sent asynchronously by passing async: true to query, and
  # its result is read afterwards by async_result. The client used to call query_async, which mysql2
  # does not define, so an asynchronous statement raised NoMethodError instead of being sent.
  describe 'an asynchronous statement' do
    before do
      allow(connection).to receive(:query).and_return(nil)
      allow(connection).to receive(:async_result).and_return(mysql_result)
    end

    it 'is sent by the query it is an option of' do
      client.query('SELECT ssn FROM users', async: true)

      expect(connection).to have_received(:query).with('SELECT ssn FROM users', { async: true })
      expect(plugin.method_names).to eq(['connection.query'])
    end

    it 'publishes the SQL it was sent with' do
      client.query('SELECT ssn FROM users', async: true)

      expect(plugin.sql_for('connection.query')).to eq(['SELECT ssn FROM users'])
    end

    # async_result is a call of its own, made after the statement was sent, so it takes the connection
    # the statement was sent on, and the SQL that was sent, from the client rather than from its
    # arguments.
    it 'reads its result through the pipeline' do
      client.query('SELECT ssn FROM users', async: true)
      client.async_result

      expect(plugin.method_names).to eq(['connection.query', 'connection.async_result'])
    end

    it 'publishes the SQL that was sent when the result is read' do
      client.query('SELECT ssn FROM users', async: true)
      client.async_result

      expect(plugin.sql_for('connection.async_result')).to eq(['SELECT ssn FROM users'])
    end

    it 'wraps the result it reads' do
      allow(mysql_result).to receive(:to_a).and_return([])

      client.query('SELECT ssn FROM users', async: true)
      client.async_result.to_a

      expect(plugin.method_names).to eq(['connection.query', 'connection.async_result', 'result.to_a'])
    end

    it 'hands the SQL that was sent to the result it reads' do
      allow(mysql_result).to receive(:to_a).and_return([])

      client.query('SELECT ssn FROM users', async: true)
      client.async_result.to_a

      expect(plugin.sql_for('result.to_a')).to eq(['SELECT ssn FROM users'])
    end

    # The result is only waiting on the connection the statement was sent on.
    it 'is refused on any other connection' do
      client.instance_variable_set(:@async_conn, instance_double(Mysql2::Client))

      expect { client.async_result }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /old connection/)
    end

    it 'forgets the connection once the result has been read' do
      client.query('SELECT ssn FROM users', async: true)
      client.async_result

      expect(client.instance_variable_get(:@async_conn)).to be_nil
    end

    # The SQL of a statement that is already finished must not be published for whatever is read next.
    it 'forgets the SQL once the result has been read' do
      client.query('SELECT ssn FROM users', async: true)
      client.async_result
      client.async_result

      expect(plugin.sql_for('connection.async_result')).to eq(['SELECT ssn FROM users', nil])
    end

    it 'remembers no connection for a synchronous statement, which is read when it is made' do
      allow(connection).to receive(:query).and_return(mysql_result)

      client.query('SELECT ssn FROM users')

      expect(client.instance_variable_get(:@async_conn)).to be_nil
    end

    it 'publishes no SQL for a synchronous statement, which is read when it is made' do
      allow(connection).to receive(:query).and_return(mysql_result)
      allow(connection).to receive(:store_result).and_return(mysql_result)

      client.query('SELECT ssn FROM users')
      client.store_result

      expect(plugin.sql_for('connection.store_result')).to eq([nil])
    end
  end

  describe 'a statement that leaves more than one result set' do
    before do
      allow(connection).to receive(:query).and_return(mysql_result)
      allow(connection).to receive(:store_result).and_return(mysql_result)
    end

    it 'takes every result set it stores through the pipeline' do
      allow(connection).to receive(:next_result).and_return(true, true, false)

      client.query('CALL two_selects()')
      client.next_result
      client.store_result
      client.next_result
      client.store_result

      expect(plugin.method_names).to eq(
        ['connection.query', 'connection.next_result', 'connection.store_result',
         'connection.next_result', 'connection.store_result']
      )
    end

    it 'publishes its SQL for every result set that is read' do
      allow(connection).to receive(:next_result).and_return(true, true, false)

      client.query('CALL two_selects()')
      client.next_result
      client.store_result
      client.next_result
      client.store_result

      expect(plugin.sql_for('connection.store_result')).to eq(['CALL two_selects()', 'CALL two_selects()'])
    end

    it 'puts the connection back for the read that follows each result set' do
      allow(connection).to receive(:next_result).and_return(true)

      client.query('CALL two_selects()')
      client.store_result
      client.next_result

      expect(client.instance_variable_get(:@async_conn)).to eq(connection)
    end

    it 'forgets the connection once there is nothing left to read' do
      allow(connection).to receive(:next_result).and_return(false)

      client.query('CALL two_selects()')
      client.next_result

      expect(client.instance_variable_get(:@async_conn)).to be_nil
    end

    it 'forgets the SQL once there is nothing left to read' do
      allow(connection).to receive(:next_result).and_return(true, false)

      client.query('CALL two_selects()')
      client.next_result
      client.next_result
      client.store_result

      expect(plugin.sql_for('connection.store_result')).to eq([nil])
    end

    # mysql2 spells this with a question mark and has no more_results, so the wrapper called a method
    # the driver does not define and the dialect named an entry nothing could ever match.
    it 'answers whether more results are pending' do
      allow(connection).to receive(:more_results?).and_return(true)

      expect(client.more_results?).to be(true)
      expect(plugin.method_names).to eq(['connection.more_results?'])
    end
  end

  # These are the calls that were left to method_missing because an application rarely makes them.
  # They still talk to the server, so they still go through the plugins, and they are entered under
  # the name the pipeline knows them by so that the connection they belong to is checked.
  describe 'a network call that has no method of its own' do
    it 'drains what is left of a statement through the pipeline' do
      allow(connection).to receive(:query).and_return(nil)
      allow(connection).to receive(:abandon_results!)

      client.query('SELECT ssn FROM users', async: true)
      client.abandon_results!

      expect(plugin.method_names).to eq(['connection.query', 'connection.abandon_results!'])
      expect(client.instance_variable_get(:@async_conn)).to be_nil
      expect(client.instance_variable_get(:@async_sql)).to be_nil
    end

    it 'refuses to drain a connection the statement was not sent on' do
      client.instance_variable_set(:@async_conn, instance_double(Mysql2::Client))
      allow(connection).to receive(:abandon_results!)

      expect { client.abandon_results! }
        .to raise_error(AwsAdvancedRubyDriverWrapper::Errors::AwsError, /old connection/)
    end

    it 'sends a server option through the pipeline' do
      allow(connection).to receive(:set_server_option).and_return(true)

      client.set_server_option(0)

      expect(plugin.method_names).to eq(['connection.set_server_option'])
    end

    it 'hands a call that does not talk to the server straight to the driver' do
      allow(connection).to receive(:affected_rows).and_return(1)

      expect(client.affected_rows).to eq(1)
      expect(plugin.method_names).to be_empty
    end
  end

  # Nothing else in the call chain has any SQL to publish.
  describe 'a call that has no SQL of its own' do
    it 'publishes no SQL' do
      allow(connection).to receive(:ping).and_return(true)
      client.ping

      expect(plugin.sql_for('connection.ping')).to eq([nil])
    end
  end

  # During a Blue/Green switchover the current connection is momentarily nil. A call in that window
  # must fail as a connection error the adapter can translate to a retryable ConnectionNotEstablished,
  # not a bare NoMethodError. AR keys that translation off Mysql2::Error::ConnectionError plus the
  # exact "MySQL client is not connected" message.
  describe 'when the current connection is nil' do
    let(:connection) { nil }

    it 'raises a Mysql2::Error::ConnectionError the adapter recognizes, rather than NoMethodError' do
      # select_db reaches the client through method_missing, where the nil guard lives.
      expect { client.select_db('other') }
        .to raise_error(Mysql2::Error::ConnectionError, /MySQL client is not connected/)
    end

    it 'guards the main query path, which reaches the connection directly rather than through method_missing' do
      expect { client.query('SELECT 1') }
        .to raise_error(Mysql2::Error::ConnectionError, /MySQL client is not connected/)
    end

    # ping/close mirror what the real mysql2 client does on a closed connection, so AR's active?/
    # disconnect handling keeps working rather than hitting a NoMethodError on nil.
    it 'returns false from ping instead of raising' do
      expect(client.ping).to be(false)
    end

    it 'treats close as a no-op instead of raising' do
      expect { client.close }.not_to raise_error
    end
  end
end
