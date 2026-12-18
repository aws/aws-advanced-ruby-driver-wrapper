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
require 'aws_advanced_ruby_driver_wrapper/utils/connection_config_parser'

RSpec.describe AwsAdvancedRubyDriverWrapper::Utils::ConnectionConfigParser do
  let(:parser) { described_class }
  let(:prefix) { AwsAdvancedRubyDriverWrapper::PropertyDefinition::FRT_MONITORING_PREFIX }

  context 'with fastest_response properties' do
    it 'accepts a valid interval and timeout' do
      expect do
        parser.parse(:postgresql, host: 'h', fastest_response_measurement_interval_sec: 12.5, fastest_response_measurement_timeout_sec: 0)
      end.not_to raise_error
    end

    it 'rejects a zero interval' do
      expect do
        parser.parse(:postgresql, host: 'h', fastest_response_measurement_interval_sec: 0)
      end.to raise_error(ArgumentError, /fastest_response_measurement_interval_sec/)
    end

    it 'rejects a negative timeout' do
      expect do
        parser.parse(:postgresql, host: 'h', fastest_response_measurement_timeout_sec: -1)
      end.to raise_error(ArgumentError, /fastest_response_measurement_timeout_sec/)
    end

    it 'splits frt_monitoring_ driver keys into the prefixed driver config' do
      config = parser.parse(:mysql2, host: 'h', frt_monitoring_read_timeout: 2)

      expect(config.prefixed_driver_config[prefix][:read_timeout]).to eq(2)
    end

    it 'splits frt_monitoring_ wrapper keys into the prefixed wrapper config' do
      config = parser.parse(:mysql2, host: 'h', frt_monitoring_pg_query_timeout_sec: 3)

      expect(config.prefixed_wrapper_config[prefix][:pg_query_timeout_sec]).to eq(3)
    end
  end
end
