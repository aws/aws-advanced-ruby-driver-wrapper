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

require 'rspec'
require 'open3'
require 'rbconfig'
require 'timeout'
require 'aws_advanced_ruby_driver_wrapper'
require 'aws_advanced_ruby_driver_wrapper/monitoring/monitor'
require 'aws_advanced_ruby_driver_wrapper/services/service_utility'

RSpec.describe AwsAdvancedRubyDriverWrapper, '.shutdown' do
  let(:core) { AwsAdvancedRubyDriverWrapper::Services::CoreServices }
  let(:test_monitor_class) do
    Class.new(AwsAdvancedRubyDriverWrapper::Monitoring::Monitor) do
      def monitor
        sleep(0.01) until stopped?
      end
    end
  end

  after { core.reset! }

  it 'drains the monitor service so background monitor threads are stopped' do
    core.monitor_service.register_type(:shutdown_test_monitor, expiration_timeout_sec: 60)
    monitor = core.monitor_service.run_if_absent(:shutdown_test_monitor, 'k1', double('container')) { |_| test_monitor_class.new }
    sleep(0.05)
    expect(monitor.state).to eq(:running)

    described_class.shutdown

    expect(monitor.state).to eq(:stopped)
  end

  it 'cleans up blue/green providers' do
    expect(AwsAdvancedRubyDriverWrapper::Plugins::BlueGreen::BlueGreenPlugin).to receive(:clean_up_providers)
    described_class.shutdown
  end
end

# Signal handlers are process-wide, so these checks run in a fresh Ruby process rather than in the
# RSpec process.
RSpec.describe 'Signal handling after requiring the gem' do
  lib_dir = File.expand_path('../../lib', __dir__)

  it 'keeps the TERM and INT handlers the application registered before the require' do
    script = <<~RUBY
      term_handler = proc {}
      int_handler = proc {}
      Signal.trap('TERM', term_handler)
      Signal.trap('INT', int_handler)
      require 'aws_advanced_ruby_driver_wrapper'
      print Signal.trap('TERM', 'DEFAULT').equal?(term_handler) && Signal.trap('INT', 'DEFAULT').equal?(int_handler)
    RUBY

    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib_dir, '-e', script)

    expect(status).to be_success, output
    expect(output).to eq('true')
  end

  # Starts a process that requires the gem and sleeps, sends it +signal+, and returns its output and
  # exit status. The process prints a marker once the wrapper's at_exit shutdown has completed.
  def run_until_signaled(lib_dir, signal)
    script = <<~RUBY
      $stdout.sync = true
      require 'aws_advanced_ruby_driver_wrapper'
      AwsAdvancedRubyDriverWrapper.singleton_class.prepend(Module.new do
        def shutdown(...)
          super
          puts 'shutdown ran'
        end
      end)
      begin
        puts 'ready'
        sleep
      rescue Interrupt
        puts 'rescued Interrupt'
        raise
      end
    RUBY

    Open3.popen3(RbConfig.ruby, '-I', lib_dir, '-e', script) do |_stdin, out, err, wait_thread|
      err_reader = Thread.new { err.read }
      Timeout.timeout(30) do
        # Wait for the exact line on stdout so the signal is never sent while the gem is still loading.
        line = out.gets
        line = out.gets until line.nil? || line.chomp == 'ready'
        raise "child exited before it was ready: #{out.read}#{err_reader.value}" if line.nil?

        Process.kill(signal, wait_thread.pid)
        status = wait_thread.value
        [out.read + err_reader.value, status]
      end
    ensure
      # Open3 waits for the child when the block ends, so kill it if it is still running (for example
      # after a timeout) instead of letting the suite hang.
      begin
        Process.kill('KILL', wait_thread.pid) if wait_thread.alive?
      rescue Errno::ESRCH
        # The child exited between the check and the kill.
      end
    end
  end

  it 'is terminated by TERM and still runs the wrapper shutdown' do
    output, status = run_until_signaled(lib_dir, 'TERM')

    expect(status.termsig).to eq(Signal.list['TERM']), output
    expect(output).to include('shutdown ran')
  end

  it 'raises Interrupt on INT, is terminated by INT, and still runs the wrapper shutdown' do
    output, status = run_until_signaled(lib_dir, 'INT')

    expect(status.termsig).to eq(Signal.list['INT']), output
    expect(output).to include('rescued Interrupt')
    expect(output).to include('shutdown ran')
  end
end
