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

# Checks that the time the execute_time plugin records for real calls is positive, no longer than the calls took as
# seen from outside the wrapper, left out for a call that raises, and cleared by a reset.
RSpec.describe 'Execute time plugin', :integration,
               disable_on_features: [Integration::TestEnvironmentFeatures::PERFORMANCE] do
  let(:plugin) { AwsAdvancedRubyDriverWrapper::Plugins::ExecuteTimePlugin }
  let(:execute_time_props) { base_wrapper_props.merge(AwsAdvancedRubyDriverWrapper::PropertyDefinition::PLUGINS.name => 'execute_time') }

  def execute_time_connect
    Integration::DriverHelper.wrapper_connect(drv, **base_config, **execute_time_props)
  end

  def execute(conn, sql)
    Integration::DriverHelper.execute(drv, conn, sql)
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
    plugin.reset_execute_time
  end

  after { plugin.reset_execute_time }

  it 'records the time taken by a query' do
    conn = execute_time_connect
    plugin.reset_execute_time

    start_ns = monotonic_ns
    result = execute(conn, 'SELECT 1 AS val').first['val'].to_i
    elapsed_ns = monotonic_ns - start_ns

    # The upper bound holds because no plugin here runs calls in the background, which would add their
    # time to the same total.
    expect(plugin.total_execute_time_ns).to be_between(1, elapsed_ns)
    expect(result).to eq(1)
  ensure
    close_quietly(conn)
  end

  it 'adds the time of each query to the total until it is reset' do
    conn = execute_time_connect
    plugin.reset_execute_time

    execute(conn, 'SELECT 1')
    after_first_ns = plugin.total_execute_time_ns
    execute(conn, 'SELECT 1')

    expect(after_first_ns).to be_positive
    expect(plugin.total_execute_time_ns).to be > after_first_ns

    plugin.reset_execute_time

    expect(plugin.total_execute_time_ns).to eq(0)
  ensure
    close_quietly(conn)
  end

  it 'does not add the time of a query that raises' do
    conn = execute_time_connect
    plugin.reset_execute_time

    expect { execute(conn, 'SELECT * FROM execute_time_table_that_does_not_exist') }.to raise_error(StandardError)

    expect(plugin.total_execute_time_ns).to eq(0)
  ensure
    close_quietly(conn)
  end

  it 'counts a query run inside a transaction once' do
    skip 'Only the pg driver has a transaction method that takes a block' unless drv == Integration::TestDriver::PG

    conn = execute_time_connect
    plugin.reset_execute_time

    start_ns = monotonic_ns
    conn.transaction { conn.exec('SELECT pg_sleep(0.2)') }
    elapsed_ns = monotonic_ns - start_ns

    # Counting the query on its own as well as inside the transaction would add its 0.2 seconds twice, which is
    # more than the whole block took.
    expect(plugin.total_execute_time_ns).to be_between(200_000_000, elapsed_ns)
  ensure
    close_quietly(conn)
  end
end
