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
require 'open3'
require 'rbconfig'

RSpec.describe 'ActiveRecord adapter registration' do
  subject(:register) { AwsAdvancedRubyDriverWrapper.register_active_record_adapters }

  let(:adapters) do
    {
      'aws_postgresql' => ['ActiveRecord::ConnectionAdapters::AwsPostgreSQLAdapter',
                           'aws_advanced_ruby_driver_wrapper/active_record/aws_postgresql_adapter'],
      'aws_mysql2' => ['ActiveRecord::ConnectionAdapters::AwsMysql2Adapter',
                       'aws_advanced_ruby_driver_wrapper/active_record/aws_mysql2_adapter'],
      'aws_trilogy' => ['ActiveRecord::ConnectionAdapters::AwsTrilogyAdapter',
                        'aws_advanced_ruby_driver_wrapper/active_record/aws_trilogy_adapter']
    }
  end

  before do
    allow(ActiveRecord).to receive(:version).and_return(Gem::Version.new(version))
    allow(ActiveRecord::ConnectionAdapters).to receive(:register)
  end

  %w[7.1.5.2 7.1.99 6.1.7].each do |unsupported|
    context "when the loaded ActiveRecord is #{unsupported}" do
      let(:version) { unsupported }

      it 'raises a LoadError naming the installed version and the minimum version' do
        expect { register }.to raise_error(
          LoadError,
          /requires ActiveRecord 7\.2 or later, but ActiveRecord #{Regexp.escape(unsupported)} is loaded/
        )
      end

      it 'does not register any adapter' do
        expect { register }.to raise_error(LoadError)
        expect(ActiveRecord::ConnectionAdapters).not_to have_received(:register)
      end
    end
  end

  %w[7.2.0 7.2.0.beta1 8.0.2 8.1.1].each do |supported|
    context "when the loaded ActiveRecord is #{supported}" do
      let(:version) { supported }

      it 'registers the aws_postgresql, aws_mysql2 and aws_trilogy adapters' do
        register

        expect(ActiveRecord.version).to eq(Gem::Version.new(supported))
        adapters.each do |name, (class_name, path)|
          expect(ActiveRecord::ConnectionAdapters).to have_received(:register).with(name, class_name, path)
        end
      end
    end
  end
end

# The spec_helper loads the adapter files directly, and each one registers itself, so whether the load
# hook registers the adapters can only be checked in a fresh Ruby process that loads neither.
RSpec.describe 'ActiveRecord load hook' do
  it 'registers the adapters when ActiveRecord::Base loads' do
    lib_dir = File.expand_path('../../lib', __dir__)
    script = <<~RUBY
      require 'active_record'
      require 'aws_advanced_ruby_driver_wrapper'
      ActiveRecord::Base
      puts %w[aws_postgresql aws_mysql2 aws_trilogy].map { |name| ActiveRecord::ConnectionAdapters.resolve(name).name }
    RUBY
    output, status = Open3.capture2e(RbConfig.ruby, '-I', lib_dir, '-e', script)

    expect(status).to be_success, output
    expect(output.split).to eq(%w[ActiveRecord::ConnectionAdapters::AwsPostgreSQLAdapter
                                  ActiveRecord::ConnectionAdapters::AwsMysql2Adapter
                                  ActiveRecord::ConnectionAdapters::AwsTrilogyAdapter])
  end
end
