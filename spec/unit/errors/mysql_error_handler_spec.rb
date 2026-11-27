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

require 'aws_advanced_ruby_driver_wrapper/errors/mysql_error_handler'
require 'aws_advanced_ruby_driver_wrapper/driver_dialects/mysql2_driver_dialect'

RSpec.describe AwsAdvancedRubyDriverWrapper::Errors::MysqlErrorHandler do
  let(:driver_dialect) { AwsAdvancedRubyDriverWrapper::DriverDialects::Mysql2DriverDialect.new }
  subject(:handler) { described_class.new(driver_dialect) }

  describe '#unknown_host_error?' do
    it 'is true for an unknown host error' do
      error = Mysql2::Error::ConnectionError.new("Unknown MySQL server host 'instance-1' (8)", nil, 2005)
      expect(handler.unknown_host_error?(error)).to be(true)
    end

    it 'is true when the unknown host error is a cause' do
      error = begin
        begin
          raise Mysql2::Error::ConnectionError.new("Unknown MySQL server host 'instance-1' (8)", nil, 2005)
        rescue Mysql2::Error
          raise AwsAdvancedRubyDriverWrapper::Errors::AwsError, 'wrapped'
        end
      rescue AwsAdvancedRubyDriverWrapper::Errors::AwsError => e
        e
      end
      expect(handler.unknown_host_error?(error)).to be(true)
    end

    it 'is false for other connection errors' do
      error = Mysql2::Error::ConnectionError.new("Can't connect to MySQL server on 'instance-1' (61)", nil, 2003)
      expect(handler.unknown_host_error?(error)).to be(false)
    end
  end

  describe '#network_error_by_sql_state?' do
    it 'returns true for 08 prefix states (except 08004)' do
      expect(handler.network_error_by_sql_state?('08001')).to be true
      expect(handler.network_error_by_sql_state?('08S01')).to be true
      expect(handler.network_error_by_sql_state?('08006')).to be true
    end

    it 'returns false for 08004 (server rejected connection)' do
      expect(handler.network_error_by_sql_state?('08004')).to be false
    end

    it 'returns false for non-network states' do
      expect(handler.network_error_by_sql_state?('28000')).to be false
      expect(handler.network_error_by_sql_state?('HY000')).to be false
    end
  end

  describe '#login_error_by_sql_state?' do
    it 'returns true for 28000' do
      expect(handler.login_error_by_sql_state?('28000')).to be true
    end

    it 'returns false for other states' do
      expect(handler.login_error_by_sql_state?('08001')).to be false
      expect(handler.login_error_by_sql_state?('HY000')).to be false
    end
  end

  describe '#read_only_error_by_sql_state?' do
    it 'returns true for HY000 with error code 1290' do
      expect(handler.read_only_error_by_sql_state?('HY000', 1290)).to be true
    end

    it 'returns true for HY000 with error code 1836' do
      expect(handler.read_only_error_by_sql_state?('HY000', 1836)).to be true
    end

    it 'returns false for HY000 with unrecognized error code' do
      expect(handler.read_only_error_by_sql_state?('HY000', 9999)).to be false
    end

    it 'returns false for HY000 with nil error code' do
      expect(handler.read_only_error_by_sql_state?('HY000', nil)).to be false
    end

    it 'returns false for wrong sql_state even with valid error code' do
      expect(handler.read_only_error_by_sql_state?('25006', 1290)).to be false
    end
  end

  describe '#network_error?' do
    it 'detects network error from exception with sql_state' do
      error = build_mysql_error('08S01')
      expect(handler.network_error?(error)).to be true
    end

    it 'returns false for non-network error' do
      error = build_mysql_error('28000')
      expect(handler.network_error?(error)).to be false
    end

    it 'walks the cause chain' do
      cause = build_mysql_error('08001')
      wrapper = build_error_with_cause(cause)
      expect(handler.network_error?(wrapper)).to be true
    end

    it 'returns false when sql_state is nil throughout chain' do
      error = StandardError.new('no sql state')
      expect(handler.network_error?(error)).to be false
    end

    it 'returns true for ConnectionError with CR_SERVER_GONE_ERROR (2006)' do
      error = build_mysql2_error('MySQL server has gone away', error_number: 2006)
      expect(handler.network_error?(error)).to be true
    end

    it 'returns true for ConnectionError with CR_SERVER_LOST (2013)' do
      error = build_mysql2_error('Lost connection to MySQL server during query', error_number: 2013)
      expect(handler.network_error?(error)).to be true
    end

    it 'returns true for ConnectionError with CR_SSL_CONNECTION_ERROR (2026)' do
      error = build_mysql2_error('TLS/SSL error: unexpected eof while reading', error_number: 2026)
      expect(handler.network_error?(error)).to be true
    end

    it 'returns false for ConnectionError with unrecognized error number' do
      error = build_mysql2_error('some error', error_number: 9999)
      expect(handler.network_error?(error)).to be false
    end

    it 'returns true for a read_timeout, which mysql2 raises as a TimeoutError with no error number' do
      error = Mysql2::Error::TimeoutError.new('Timeout waiting for a response from the last query. (waited 1 seconds)')
      expect(handler.network_error?(error)).to be true
    end

    it 'returns true for a read_timeout wrapped by another error' do
      cause = Mysql2::Error::TimeoutError.new('Timeout waiting for a response from the last query. (waited 1 seconds)')
      expect(handler.network_error?(build_error_with_cause(cause))).to be true
    end

    it 'returns false for a lock wait timeout (1205), which mysql2 also raises as a TimeoutError' do
      error = build_mysql2_error('Lock wait timeout exceeded; try restarting transaction', error_number: 1205,
                                                                                           sql_state: 'HY000')
      expect(error).to be_a(Mysql2::Error::TimeoutError)
      expect(handler.network_error?(error)).to be false
    end

    it 'returns true for a wait_timeout disconnect by the server (4031)' do
      error = build_mysql2_error('The client was disconnected by the server because of inactivity.',
                                 error_number: 4031, sql_state: 'HY000')
      expect(error).not_to be_a(Mysql2::Error::ConnectionError)
      expect(handler.network_error?(error)).to be true
    end

    it 'returns true for CR_SERVER_LOST_EXTENDED (2055), which mysql2 raises as a plain Mysql2::Error' do
      error = build_mysql2_error("Lost connection to MySQL server at 'reading initial communication packet'",
                                 error_number: 2055, sql_state: 'HY000')
      expect(error).not_to be_a(Mysql2::Error::ConnectionError)
      expect(handler.network_error?(error)).to be true
    end
  end

  describe '#login_error?' do
    it 'detects login error from exception' do
      error = build_mysql_error('28000')
      expect(handler.login_error?(error)).to be true
    end

    it 'walks the cause chain' do
      cause = build_mysql_error('28000')
      wrapper = build_error_with_cause(cause)
      expect(handler.login_error?(wrapper)).to be true
    end
  end

  describe '#read_only_error?' do
    it 'detects read-only error using sql_state and error_number' do
      error = build_mysql_error('HY000', error_number: 1290)
      expect(handler.read_only_error?(error)).to be true
    end

    it 'returns false when error_number is missing' do
      error = build_mysql_error('HY000')
      expect(handler.read_only_error?(error)).to be false
    end

    it 'walks the cause chain for read-only detection' do
      cause = build_mysql_error('HY000', error_number: 1836)
      wrapper = build_error_with_cause(cause)
      expect(handler.read_only_error?(wrapper)).to be true
    end
  end

  private

  # Build a mock that behaves like Mysql2::Error with sql_state and optional error_number
  def build_mysql_error(sql_state, error_number: nil)
    klass = Class.new(StandardError) do
      attr_reader :sql_state, :error_number

      def initialize(msg, sql_state, error_number)
        super(msg)
        @sql_state = sql_state
        @error_number = error_number
      end
    end
    klass.new('test error', sql_state, error_number)
  end

  # Builds a real Mysql2 error the way the C extension does, so the class mysql2 picks for the code is used.
  def build_mysql2_error(message, error_number: nil, sql_state: nil)
    Mysql2::Error.new_with_args(message, nil, error_number, sql_state)
  end

  def build_error_with_cause(cause)
    begin
      raise cause
    rescue StandardError
      raise StandardError, 'wrapper error'
    end
  rescue StandardError => e
    e
  end

  describe '#database_error?' do
    it 'is true when the error reports a SQLSTATE' do
      expect(handler.database_error?(double(sql_state: '42S02'))).to be true
    end

    it 'is false when the error reports no SQLSTATE' do
      expect(handler.database_error?(StandardError.new)).to be false
    end
  end

  describe '#schema_error?' do
    it 'is true for a class-42 SQLSTATE' do
      expect(handler.schema_error?(double(sql_state: '42S02'))).to be true
    end

    it 'is false for a non-42 SQLSTATE' do
      expect(handler.schema_error?(double(sql_state: 'HY000'))).to be false
    end

    it 'is false when the error reports no SQLSTATE' do
      expect(handler.schema_error?(StandardError.new)).to be false
    end
  end
end
