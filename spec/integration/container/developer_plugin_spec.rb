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

require 'active_record'
require_relative 'integration_helper'
require_relative 'utils/test_utils'
require_relative 'utils/test_environment'
require_relative 'utils/test_environment_features'
require_relative 'utils/test_driver'
require_relative 'utils/driver_helper'
require_relative 'utils/database_engine_deployment'
require_relative 'utils/rds_test_utility'
require_relative 'utils/retry_helper'
require_relative 'utils/topology_helper'
require 'aws_advanced_ruby_driver_wrapper'
require 'aws_advanced_ruby_driver_wrapper/active_record/aws_mysql2_adapter'
require 'aws_advanced_ruby_driver_wrapper/active_record/aws_trilogy_adapter'
require 'aws_advanced_ruby_driver_wrapper/active_record/aws_postgresql_adapter'

# Checks that the exceptions queued in ExceptionSimulatorManager reach the application through a real
# connection, under the method names each driver's client gives the pipeline, and that the connection
# works normally once the exception has been raised.
RSpec.describe 'Developer plugin', :integration,
               disable_on_features: [Integration::TestEnvironmentFeatures::PERFORMANCE] do
  let(:simulator) { AwsAdvancedRubyDriverWrapper::Plugins::Dev::ExceptionSimulatorManager }
  let(:simulated_error_class) { Class.new(StandardError) }
  let(:dev_props) { base_wrapper_props.merge(AwsAdvancedRubyDriverWrapper::PropertyDefinition::PLUGINS.name => 'dev') }

  # The name the client gives the pipeline for the call DriverHelper.execute makes.
  let(:query_method_name) { drv == Integration::TestDriver::PG ? 'connection.exec' : 'connection.query' }

  def dev_connect
    Integration::DriverHelper.wrapper_connect(drv, **base_config, **dev_props)
  end

  def select_one(conn)
    Integration::DriverHelper.execute(drv, conn, 'SELECT 1 AS val').first['val'].to_i
  end

  def close_quietly(conn)
    Integration::DriverHelper.close(drv, conn) if conn
  rescue StandardError => e
    Integration::TestUtils.logger.debug("Ignoring error closing the test connection: #{e.class}")
  end

  # An error each driver's error handler classifies as a lost connection.
  def simulated_network_error
    case drv
    when Integration::TestDriver::PG then PG::ConnectionBad.new('server closed the connection unexpectedly')
    when Integration::TestDriver::MYSQL2 then Mysql2::Error.new('Lost connection to MySQL server during query', nil, 2013)
    when Integration::TestDriver::TRILOGY then Trilogy::SyscallError::ECONNRESET.new('simulated')
    else raise "Unsupported driver: #{drv}"
    end
  end

  # Whether +error+, or an error it was raised from, is the simulated one.
  def simulated?(error)
    until error.nil?
      return true if error.is_a?(simulated_error_class)

      error = error.cause
    end
    false
  end

  before do
    skip 'No allowed drivers for this environment' if drv.nil?
  end

  after { simulator.reset }

  it 'raises the queued exception from the next connection attempt only' do
    simulator.raise_exception_on_next_connect(simulated_error_class.new('simulated connect failure'))

    expect { dev_connect }.to raise_error(simulated_error_class)

    conn = dev_connect
    expect(select_one(conn)).to eq(1)
  ensure
    close_quietly(conn)
  end

  it 'raises the exception the connect callback returns' do
    simulator.connect_callback = lambda do |_host_info, _driver_props, is_initial_connection|
      simulated_error_class.new('simulated connect failure') if is_initial_connection
    end

    expect { dev_connect }.to raise_error(simulated_error_class)

    simulator.connect_callback = nil
    conn = dev_connect
    expect(select_one(conn)).to eq(1)
  ensure
    close_quietly(conn)
  end

  it 'raises the queued exception from the next query on an open connection only' do
    conn = dev_connect
    simulator.raise_exception_on_next_call(simulated_error_class.new('simulated query failure'), method_name: query_method_name)

    expect { select_one(conn) }.to raise_error(simulated_error_class)
    expect(select_one(conn)).to eq(1)
  ensure
    close_quietly(conn)
  end

  it 'raises the exception the method callback returns for the statement it chooses' do
    conn = dev_connect
    simulator.method_callback = lambda do |_method_name, *args, **|
      simulated_error_class.new('simulated query failure') if args.first.to_s.include?('dev_plugin_probe')
    end

    expect { Integration::DriverHelper.execute(drv, conn, 'SELECT 1 AS dev_plugin_probe') }.to raise_error(simulated_error_class)
    expect(select_one(conn)).to eq(1)
  ensure
    close_quietly(conn)
  end

  # Listed after failover, the plugin raises inside it, so a simulated network error makes the failover
  # plugin fail over. The writer is still up, so it reconnects to the writer.
  it 'triggers failover with a simulated network error',
     features: [Integration::TestEnvironmentFeatures::FAILOVER_SUPPORTED],
     deployments: [Integration::DatabaseEngineDeployment::AURORA] do
    rds_util = Integration::RdsTestUtility.utility
    props = dev_props.merge(AwsAdvancedRubyDriverWrapper::PropertyDefinition::PLUGINS.name => 'failover,dev',
                            AwsAdvancedRubyDriverWrapper::PropertyDefinition::FAILOVER_TIMEOUT_SEC.name => 90)
    conn = Integration::DriverHelper.wrapper_connect(drv, **base_config, **props)
    discovered = Integration::TopologyHelper.wait_for_topology(cluster_id: env.cluster_name, min_instances: info.instances.size,
                                                               require_instance_hosts: false)
    expect(discovered).to be(true), 'Topology was not discovered before the simulated failure'

    simulator.raise_exception_on_next_call(simulated_network_error, method_name: query_method_name)

    expect { select_one(conn) }.to raise_error(AwsAdvancedRubyDriverWrapper::Errors::FailoverSuccessError)
    expect(Integration::RetryHelper.verify_writer(rds_util, rds_util.query_instance_id(conn))).to be true
  ensure
    close_quietly(conn)
  end

  context 'with ActiveRecord' do
    def adapter_config
      adapter = case drv
                when Integration::TestDriver::PG then 'aws_postgresql'
                when Integration::TestDriver::MYSQL2 then 'aws_mysql2'
                when Integration::TestDriver::TRILOGY then 'aws_trilogy'
                else raise "Unsupported driver: #{drv}"
                end

      {
        adapter: adapter,
        host: writer.host,
        port: writer.port,
        username: info.username,
        password: info.password,
        database: info.default_dbname,
        connect_timeout: 10,
        **dev_props
      }
    end

    before do
      ActiveRecord::Base.connection_handler.clear_all_connections!
      ActiveRecord::Base.establish_connection(adapter_config)
    end

    after do
      ActiveRecord::Base.connection_handler.clear_all_connections!
    end

    it 'surfaces the simulated exception from a query and runs the next query normally' do
      expect(ActiveRecord::Base.connection.select_value('SELECT 1').to_i).to eq(1)
      simulator.method_callback = lambda do |_method_name, *args, **|
        simulated_error_class.new('simulated query failure') if args.first.to_s.include?('dev_plugin_probe')
      end

      expect { ActiveRecord::Base.connection.select_value('SELECT 1 AS dev_plugin_probe') }
        .to(raise_error { |error| expect(simulated?(error)).to be(true), "expected a simulated error, got #{error.inspect}" })

      simulator.method_callback = nil
      expect(ActiveRecord::Base.connection.select_value('SELECT 1').to_i).to eq(1)
    end

    # A callback rather than a queued exception, which is raised only once: ActiveRecord may retry a
    # failed connection attempt, and the retry would succeed.
    it 'surfaces the simulated exception from the connection attempt' do
      simulator.connect_callback = ->(*) { simulated_error_class.new('simulated connect failure') }

      expect { ActiveRecord::Base.connection.select_value('SELECT 1') }
        .to(raise_error { |error| expect(simulated?(error)).to be(true), "expected a simulated error, got #{error.inspect}" })

      simulator.connect_callback = nil
      expect(ActiveRecord::Base.connection.select_value('SELECT 1').to_i).to eq(1)
    end
  end
end
