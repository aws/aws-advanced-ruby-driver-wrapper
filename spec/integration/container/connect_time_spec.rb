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
require 'aws_advanced_ruby_driver_wrapper'

# Checks that the time the connect_time plugin records for a real connection is positive, no longer
# than the connection attempt took as seen from outside the wrapper, and cleared by a reset.
RSpec.describe 'Connect time plugin', :integration,
               disable_on_features: [Integration::TestEnvironmentFeatures::PERFORMANCE] do
  let(:plugin) { AwsAdvancedRubyDriverWrapper::Plugins::ConnectTimePlugin }
  let(:connect_time_props) { base_wrapper_props.merge(AwsAdvancedRubyDriverWrapper::PropertyDefinition::PLUGINS.name => 'connect_time') }

  def connect_time_connect
    Integration::DriverHelper.wrapper_connect(drv, **base_config, **connect_time_props)
  end

  def monotonic_ns
    Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)
  end

  def close_quietly(conn)
    Integration::DriverHelper.close(drv, conn) if conn
  rescue StandardError => e
    Integration::TestUtils.logger.debug("Ignoring error closing the test connection: #{e.class}")
  end

  before do
    skip 'No allowed drivers for this environment' if drv.nil?
    plugin.reset_connect_time
  end

  after { plugin.reset_connect_time }

  it 'records the time taken to open a connection' do
    start_ns = monotonic_ns
    conn = connect_time_connect
    elapsed_ns = monotonic_ns - start_ns

    # The upper bound holds because no plugin here opens connections in the background, which
    # would add their time to the same total.
    expect(plugin.total_connect_time_ns).to be_between(1, elapsed_ns)
    expect(Integration::DriverHelper.execute(drv, conn, 'SELECT 1 AS val').first['val'].to_i).to eq(1)
  ensure
    close_quietly(conn)
  end

  it 'adds the time of each connection to the total until it is reset' do
    first = connect_time_connect
    after_first_ns = plugin.total_connect_time_ns
    second = connect_time_connect

    expect(after_first_ns).to be_positive
    expect(plugin.total_connect_time_ns).to be > after_first_ns

    plugin.reset_connect_time

    expect(plugin.total_connect_time_ns).to eq(0)
  ensure
    close_quietly(first)
    close_quietly(second)
  end
end
