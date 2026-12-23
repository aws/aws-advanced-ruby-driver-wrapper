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
require_relative 'utils/driver_helper'
require_relative 'utils/database_engine_deployment'
require_relative 'utils/proxy_helper'
require_relative 'utils/rds_test_utility'
require_relative 'utils/topology_helper'
require 'aws_advanced_ruby_driver_wrapper'

# Integration tests for how host availability marks are shared between connections and expire.
#
# The initial_connection plugin substitutes a reader instance for the reader cluster endpoint, and marks each
# instance it can't reach unavailable. With every instance endpoint cut off, it falls back to the reader cluster
# endpoint, which stays reachable. That makes the marks observable: a later connection either tries the instances
# again or skips them.
RSpec.describe 'HostAvailability', :integration,
               deployments: [
                 Integration::DatabaseEngineDeployment::AURORA,
                 Integration::DatabaseEngineDeployment::RDS_MULTI_AZ_CLUSTER
               ],
               features: [Integration::TestEnvironmentFeatures::NETWORK_OUTAGES_ENABLED],
               disable_on_features: [Integration::TestEnvironmentFeatures::PERFORMANCE] do
  let(:props) { AwsAdvancedRubyDriverWrapper::PropertyDefinition }
  let(:rds_utils) { AwsAdvancedRubyDriverWrapper::Utils::RdsUtils }
  let(:proxy_info) { env.proxy_database_info }

  # Each failed candidate is followed by a sleep of the retry interval, so a connection that tries an instance
  # takes at least this much longer than one that skips every instance. Both also wait for a topology refresh after
  # falling back to the endpoint, which can take a few seconds while the instances are cut off, so connection times
  # are only compared with each other.
  let(:retry_interval_sec) { 3.0 }

  let(:availability_props) do
    base_wrapper_props.merge(
      props::PLUGINS.name => 'initial_connection',
      props::CLUSTER_INSTANCE_HOST_PATTERN.name =>
        "?.#{proxy_info.instance_endpoint_suffix}:#{proxy_info.instance_endpoint_port}",
      props::INITIAL_CONNECTION_RETRY_TIMEOUT_SEC.name => 30.0,
      props::INITIAL_CONNECTION_RETRY_INTERVAL_SEC.name => retry_interval_sec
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

  before do
    skip 'No allowed drivers for this environment' if drv.nil?
    enable_on_num_instances(min_instances: 2)
  end

  def connected_host(conn)
    conn.instance_variable_get(:@service_container).connection_service.current_host_info.host
  end

  # The availability the connection's own host list shows for each instance host.
  def instance_availabilities(conn)
    conn.instance_variable_get(:@service_container).host_service.all_hosts
        .select { |h| h.host.end_with?(proxy_info.instance_endpoint_suffix) }
        .to_h { |h| [h.host, h.availability] }
  end

  # Warms the topology through the proxies while they are still up, so that the plugin has instance hosts to
  # substitute once connectivity is cut.
  def warm_proxied_topology(connection_props)
    discovered = Integration::TopologyHelper.warm_topology_cache(
      drv: drv, config: proxied_reader_cluster_config, props: connection_props,
      min_instances: proxy_info.instances.size, require_instance_hosts: false,
      instance_suffix: proxy_info.instance_endpoint_suffix
    )
    expect(discovered).to be(true), 'The proxied topology was not discovered before connectivity was cut'
  end

  # Whether the proxied reader cluster endpoint serves a reader, retrying for a while. The fallback connections
  # verify the reader role, so they can't succeed while a transient reader endpoint cutover points it at the writer.
  def reader_endpoint_serving_reader?(timeout_secs: 30, delay_secs: 0.5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_secs
    loop do
      conn = nil
      begin
        conn = Integration::DriverHelper.native_connect(drv, **proxied_reader_cluster_config)
        return true if Integration::RdsTestUtility.query_host_role(conn, env.engine) == :reader
      rescue StandardError
        # The endpoint is momentarily unreachable; retry until the deadline.
      ensure
        Integration::DriverHelper.close(drv, conn) if conn
      end
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      sleep(delay_secs)
    end
    false
  end

  def skip_unless_reader_endpoint_serves_reader
    return if reader_endpoint_serving_reader?

    skip 'The proxied reader cluster endpoint is not serving a reader (transient reader endpoint cutover), so the ' \
         'fallback connections have no reader to verify against'
  end

  def timed_connect(connection_props)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    conn = Integration::DriverHelper.wrapper_connect(drv, **proxied_reader_cluster_config, **connection_props)
    [conn, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started]
  end

  it 'skips the instances another connection found unreachable' do
    connections = []
    warm_proxied_topology(availability_props)
    skip_unless_reader_endpoint_serves_reader
    Integration::ProxyHelper.disable_instance_connectivity

    # The first connection tries the instances, marks each one unavailable, and falls back to the endpoint.
    first, first_elapsed = timed_connect(availability_props)
    connections << first
    expect(connected_host(first)).to eq(proxy_info.cluster_read_only_endpoint)
    expect(first_elapsed).to be >= retry_interval_sec
    expect(instance_availabilities(first).values).to include(:unavailable)

    # The second connection sees the first one's marks, so it falls back without trying any instance.
    second, second_elapsed = timed_connect(availability_props)
    connections << second
    expect(connected_host(second)).to eq(proxy_info.cluster_read_only_endpoint)
    # Half the retry interval leaves room for jitter in connect times.
    expect(second_elapsed).to be < first_elapsed - (retry_interval_sec / 2)
    expect(instance_availabilities(second).values).to include(:unavailable)
  ensure
    Integration::ProxyHelper.enable_all_connectivity
    connections&.each { |conn| Integration::DriverHelper.close(drv, conn) if conn }
  end

  it 'retries an instance once its exponential_backoff period ends, for every connection' do
    connections = []
    # The first backoff period is the initial backoff time, 10 seconds. It must outlast the first connection's
    # attempts at every reader, one retry interval each, or the first connection would retry a reader whose
    # backoff had already ended instead of falling back to the endpoint.
    backoff_props = availability_props.merge(
      props::INITIAL_CONNECTION_RETRY_INTERVAL_SEC.name => 1.0,
      props::DEFAULT_HOST_AVAILABILITY_STRATEGY.name => 'exponential_backoff',
      props::HOST_AVAILABILITY_STRATEGY_INITIAL_BACKOFF_TIME_SEC.name => 10.0
    )
    warm_proxied_topology(backoff_props)
    skip_unless_reader_endpoint_serves_reader
    Integration::ProxyHelper.disable_instance_connectivity

    first, = timed_connect(backoff_props)
    connections << first
    expect(connected_host(first)).to eq(proxy_info.cluster_read_only_endpoint)

    # The instances recover, and the backoff period ends. A new connection, which shares the backoff, tries them
    # again and connects to one.
    Integration::ProxyHelper.enable_all_connectivity
    sleep(10.5)

    second, = timed_connect(backoff_props)
    connections << second
    expect(connected_host(second)).to end_with(proxy_info.instance_endpoint_suffix)
    expect(Integration::RdsTestUtility.query_host_role(second, env.engine)).to eq(:reader)
  ensure
    Integration::ProxyHelper.enable_all_connectivity
    connections&.each { |conn| Integration::DriverHelper.close(drv, conn) if conn }
  end
end
