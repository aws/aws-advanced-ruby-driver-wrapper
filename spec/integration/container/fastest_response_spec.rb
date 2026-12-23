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
require_relative 'utils/test_environment'
require_relative 'utils/test_environment_features'
require_relative 'utils/database_engine_deployment'
require_relative 'utils/driver_helper'
require_relative 'utils/proxy_helper'
require_relative 'utils/rds_test_utility'
require_relative 'utils/topology_helper'
require 'aws_advanced_ruby_driver_wrapper'

# Integration test for the fastest_response host selection strategy.
#
# Every instance but one is slowed with a Toxiproxy latency toxic. The initial_connection plugin connects
# through the proxied reader cluster endpoint and substitutes a reader chosen by the fastest_response
# strategy, so each connection should land on the one reader that was left fast.
RSpec.describe 'FastestResponseStrategy', :integration,
               features: [Integration::TestEnvironmentFeatures::NETWORK_OUTAGES_ENABLED],
               deployments: [
                 Integration::DatabaseEngineDeployment::AURORA,
                 Integration::DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER
               ],
               disable_on_features: [Integration::TestEnvironmentFeatures::PERFORMANCE] do
  let(:props) { AwsAdvancedRubyDriverWrapper::PropertyDefinition }
  let(:proxy_info) { env.proxy_database_info }

  # Slow enough that the slowed readers always measure well above the fast one, even with proxy jitter.
  let(:latency_ms) { 500 }
  let(:measurement_interval_sec) { 5.0 }
  let(:monitor_warmup_sec) { 20 }
  let(:iterations) { 10 }

  let(:fastest_response_props) do
    base_wrapper_props.merge(
      props::PLUGINS.name => 'initial_connection,fastest_response',
      props::INITIAL_CONNECTION_HOST_SELECTOR_STRATEGY.name => 'fastest_response',
      props::CLUSTER_INSTANCE_HOST_PATTERN.name =>
        "?.#{proxy_info.instance_endpoint_suffix}:#{proxy_info.instance_endpoint_port}",
      props::FASTEST_RESPONSE_MEASUREMENT_INTERVAL_SEC.name => measurement_interval_sec,
      connect_timeout: 10
    )
  end

  let(:proxied_reader_cluster_config) do
    Integration::DriverHelper.native_config(
      drv,
      host: proxy_info.cluster_read_only_endpoint,
      port: proxy_info.cluster_read_only_endpoint_port,
      user: proxy_info.username,
      password: proxy_info.password,
      dbname: proxy_info.default_dbname
    )
  end

  after { Integration::ProxyHelper.clear_all_latencies }

  it 'always selects the fastest reader' do
    enable_on_num_instances(min_instances: 3)

    # The writer is first. The reader at index 1 stays fast, every instance after it is slowed.
    fast_reader_id = proxy_info.instances[1].instance_id
    proxy_info.instances.drop(2).each { |i| Integration::ProxyHelper.set_latency(i.instance_id, latency_ms) }

    discovered = Integration::TopologyHelper.warm_topology_cache(
      drv: drv, config: proxied_reader_cluster_config, props: fastest_response_props,
      min_instances: proxy_info.instances.size, require_instance_hosts: false,
      instance_suffix: proxy_info.instance_endpoint_suffix
    )
    expect(discovered).to be(true), 'The proxied topology was not discovered before measuring'

    # Lets the response time monitor measure every host at least once.
    sleep(monitor_warmup_sec)

    selected = Array.new(iterations) do
      conn = Integration::DriverHelper.wrapper_connect(drv, **proxied_reader_cluster_config, **fastest_response_props)
      begin
        Integration::RdsTestUtility.utility.query_instance_id(conn)
      ensure
        Integration::DriverHelper.close(drv, conn)
      end
    end

    expect(selected).to all(eq(fast_reader_id))
  end
end
