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

require_relative '../../spec_helper'
require 'aws_advanced_ruby_driver_wrapper/plugins/execute_time_plugin'

RSpec.describe AwsAdvancedRubyDriverWrapper::Plugins::ExecuteTimePlugin do
  let(:service_container) { double('service_container') }
  let(:ticks) { [1_000, 4_500] }
  let(:clock) { -> { ticks.shift } }
  let(:plugin) { described_class.new(service_container, {}, clock: clock) }

  before { described_class.reset_execute_time }

  describe '#subscribed_methods' do
    context 'given a new plugin' do
      it 'subscribes to every method' do
        expect(plugin.subscribed_methods).to eq(Set['*'])
      end
    end
  end

  describe '#execute' do
    context 'when the call succeeds' do
      it 'returns the result of the call' do
        callable = -> { :rows }

        expect(plugin.execute('query', callable)).to eq(:rows)
      end

      it 'adds the elapsed nanoseconds to the total' do
        plugin.execute('query', -> { :rows })

        expect(described_class.total_execute_time_ns).to eq(3_500)
      end
    end

    context 'with several calls' do
      let(:ticks) { [0, 100, 100, 350] }

      it 'accumulates the total across calls' do
        plugin.execute('query', -> { :first })
        plugin.execute('query', -> { :second })

        expect(described_class.total_execute_time_ns).to eq(350)
      end
    end

    context 'with two plugin instances' do
      let(:first_ticks) { [0, 200] }
      let(:second_ticks) { [10, 40] }
      let(:first_plugin) { described_class.new(service_container, {}, clock: -> { first_ticks.shift }) }
      let(:second_plugin) { described_class.new(service_container, {}, clock: -> { second_ticks.shift }) }

      it 'shares one total between them' do
        first_plugin.execute('query', -> { :first })
        second_plugin.execute('query', -> { :second })

        expect(described_class.total_execute_time_ns).to eq((200 - 0) + (40 - 10))
      end
    end

    context 'when the call raises' do
      it 'propagates the error and leaves the total unchanged' do
        callable = -> { raise IOError }

        expect { plugin.execute('query', callable) }.to raise_error(IOError)
        expect(described_class.total_execute_time_ns).to eq(0)
      end
    end

    context 'with a call run inside another call' do
      let(:ticks) { [0, 10, 40, 100] }

      it 'adds the time of the outer call only' do
        plugin.execute('transaction', -> { plugin.execute('query', -> { :inner }) })

        expect(described_class.total_execute_time_ns).to eq(100)
      end

      it 'adds the time of the next call after a nested call raised' do
        expect { plugin.execute('transaction', -> { plugin.execute('query', -> { raise IOError }) }) }.to raise_error(IOError)
        ticks.replace([0, 500])
        plugin.execute('query', -> { :rows })

        expect(described_class.total_execute_time_ns).to eq(500)
      end
    end

    context 'given extra arguments' do
      let(:callable) { double('callable', call: :ok) }

      it 'calls the pipeline without forwarding them' do
        allow(callable).to receive(:call).and_return(:ok)

        plugin.execute('query', callable, 'a', k: 1)

        expect(callable).to have_received(:call).with(no_args).once
      end
    end

    context 'with concurrent callers' do
      let(:thread_count) { 8 }
      let(:calls_per_thread) { 100 }
      let(:step_ns) { 10 }
      # Every call to the clock advances the calling thread's own counter by 10 ns, so each execute
      # (one clock call at the start, one at the end) measures exactly 10 ns however the threads interleave.
      let(:counters) { Concurrent::Map.new }
      let(:clock) do
        lambda do
          counters.compute_if_absent(Thread.current) { Concurrent::AtomicFixnum.new(-step_ns) }.update { |value| value + step_ns }
        end
      end

      it 'loses no updates' do
        gate = Concurrent::CountDownLatch.new(1)
        threads = Array.new(thread_count) do
          Thread.new do
            gate.wait
            calls_per_thread.times { plugin.execute('query', -> { :rows }) }
          end
        end

        gate.count_down
        threads.each(&:join)

        expect(described_class.total_execute_time_ns).to eq(8_000)
      end
    end
  end

  describe '.reset_execute_time' do
    context 'given a recorded total' do
      it 'sets the total back to zero' do
        plugin.execute('query', -> { :rows })
        expect(described_class.total_execute_time_ns).to eq(3_500)

        described_class.reset_execute_time

        expect(described_class.total_execute_time_ns).to eq(0)
      end
    end
  end
end
