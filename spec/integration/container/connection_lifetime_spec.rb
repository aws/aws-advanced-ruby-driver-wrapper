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

require_relative 'integration_helper'
require_relative 'utils/test_utils'
require_relative 'utils/test_environment'
require_relative 'utils/test_environment_features'
require_relative 'utils/test_driver'
require_relative 'utils/driver_helper'
require_relative 'utils/proxy_helper'
require_relative 'utils/database_engine_deployment'
require 'aws_advanced_ruby_driver_wrapper'

# The plugin only checks a connection's age when a call starts, so each example waits past the lifetime and then
# compares the server session id before and after: a different id means a new physical connection.
RSpec.describe 'Connection lifetime', :integration,
               deployments: [Integration::DatabaseEngineDeployment::AURORA,
                             Integration::DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER,
                             Integration::DatabaseEngineDeployment::RDS_MULTI_AZ_INSTANCE],
               disable_on_features: [Integration::TestEnvironmentFeatures::PERFORMANCE] do
  let(:lifetime_sec) { 1.0 }
  let(:past_lifetime_sec) { lifetime_sec * 2 }
  let(:errors) { AwsAdvancedRubyDriverWrapper::Errors }

  def lifetime_props(action)
    base_wrapper_props.merge(
      AwsAdvancedRubyDriverWrapper::PropertyDefinition::PLUGINS.name => 'connection_lifetime',
      AwsAdvancedRubyDriverWrapper::PropertyDefinition::CONNECTION_LIFETIME_SEC.name => lifetime_sec,
      AwsAdvancedRubyDriverWrapper::PropertyDefinition::CONNECTION_LIFETIME_ACTION.name => action
    )
  end

  def lifetime_connect(action, config: base_config, **extra_props)
    Integration::DriverHelper.wrapper_connect(drv, **config, **lifetime_props(action), **extra_props)
  end

  def session_id(conn)
    sql = drv == Integration::TestDriver::PG ? 'SELECT pg_backend_pid() AS id' : 'SELECT CONNECTION_ID() AS id'
    Integration::DriverHelper.execute(drv, conn, sql).first['id'].to_i
  end

  def execute(conn, sql)
    Integration::DriverHelper.execute(drv, conn, sql)
  end

  def close_quietly(conn)
    Integration::DriverHelper.close(drv, conn) if conn
  rescue StandardError => e
    Integration::TestUtils.logger.debug("Ignoring error closing the test connection: #{e.class}")
  end

  before do
    skip 'No allowed drivers for this environment' if drv.nil?
  end

  it 'replaces an expired connection with a new physical connection' do
    conn = lifetime_connect('reconnect')
    initial_session_id = session_id(conn)

    sleep(past_lifetime_sec)

    expect { session_id(conn) }.to raise_error(errors::ConnectionLifetimeSuccessError)
    replacement_session_id = session_id(conn)
    Integration::TestUtils.logger.info("Session before reconnect: #{initial_session_id}, after: #{replacement_session_id}")
    expect(replacement_session_id).not_to eq(initial_session_id)
  ensure
    close_quietly(conn)
  end

  it 'closes an expired connection and refuses every later call until a new connection is opened' do
    conn = lifetime_connect('close')
    initial_session_id = session_id(conn)

    sleep(past_lifetime_sec)

    expect { session_id(conn) }.to raise_error(errors::ConnectionLifetimeExpiredError)
    expect { session_id(conn) }.to raise_error(errors::ConnectionLifetimeExpiredError)

    close_quietly(conn)
    conn = lifetime_connect('close')
    expect(session_id(conn)).not_to eq(initial_session_id)
  ensure
    close_quietly(conn)
  end

  it 'waits for an open transaction to end before reconnecting' do
    conn = lifetime_connect('reconnect')

    execute(conn, 'BEGIN')
    transaction_session_id = session_id(conn)

    sleep(past_lifetime_sec)

    # The transaction commits on the connection it started on.
    expect(session_id(conn)).to eq(transaction_session_id)
    execute(conn, 'COMMIT')

    expect { session_id(conn) }.to raise_error(errors::ConnectionLifetimeSuccessError)
    expect(session_id(conn)).not_to eq(transaction_session_id)
  ensure
    close_quietly(conn)
  end

  it 'keeps failing while the host is unreachable and reconnects once it returns',
     features: [Integration::TestEnvironmentFeatures::NETWORK_OUTAGES_ENABLED],
     deployments: [Integration::DatabaseEngineDeployment::AURORA,
                   Integration::DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER] do
    proxy_info = env.proxy_database_info
    proxy_instance = proxy_info.instances.first
    conn = lifetime_connect(
      'reconnect',
      config: proxy_config,
      AwsAdvancedRubyDriverWrapper::PropertyDefinition::CLUSTER_INSTANCE_HOST_PATTERN.name =>
        "?.#{proxy_info.instance_endpoint_suffix}:#{proxy_info.instance_endpoint_port}"
    )
    session_id(conn)

    sleep(past_lifetime_sec)

    Integration::ProxyHelper.disable_connectivity(proxy_instance.instance_id)
    begin
      expect { session_id(conn) }.to raise_error(errors::ConnectionLifetimeFailedError)
      expect { session_id(conn) }.to raise_error(errors::ConnectionLifetimeFailedError)
    ensure
      Integration::ProxyHelper.enable_connectivity(proxy_instance.instance_id)
    end

    expect { session_id(conn) }.to raise_error(errors::ConnectionLifetimeSuccessError)
    expect(session_id(conn)).to be_positive
  ensure
    Integration::ProxyHelper.enable_connectivity(proxy_instance.instance_id) if proxy_instance
    close_quietly(conn)
  end
end
