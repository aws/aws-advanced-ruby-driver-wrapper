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

require 'aws_advanced_ruby_driver_wrapper/errors/multi_az_cluster_pg_error_handler'
require 'aws_advanced_ruby_driver_wrapper/driver_dialects/pg_driver_dialect'

RSpec.describe AwsAdvancedRubyDriverWrapper::Errors::MultiAzClusterPgErrorHandler do
  let(:driver_dialect) { AwsAdvancedRubyDriverWrapper::DriverDialects::PgDriverDialect.new }
  subject(:handler) { described_class.new(driver_dialect) }

  describe '#network_error_by_sql_state?' do
    it 'treats 28000 (access denied during writer reboot) as a temporary failure' do
      expect(handler.network_error_by_sql_state?('28000')).to be true
    end

    it 'treats insufficient resources (53xxx) and internal error (XXxxx) as network errors' do
      expect(handler.network_error_by_sql_state?('53300')).to be true
      expect(handler.network_error_by_sql_state?('XX000')).to be true
    end

    it 'keeps the base network states' do
      %w[57P01 57P02 57P03 58000 08006 99000 F0000].each do |state|
        expect(handler.network_error_by_sql_state?(state)).to be true
      end
    end

    it 'returns false for nil and unrelated states' do
      expect(handler.network_error_by_sql_state?(nil)).to be false
      expect(handler.network_error_by_sql_state?('25006')).to be false
    end

    it 'treats 08004 (no password) as a network error — unlike the base handler' do
      expect(handler.network_error_by_sql_state?('08004')).to be true
      expect(handler.login_error_by_sql_state?('08004')).to be false
    end
  end

  describe '#login_error_by_sql_state?' do
    it 'does not treat 28000 as a login error' do
      expect(handler.login_error_by_sql_state?('28000')).to be false
    end

    it 'treats 28P01 (wrong password) as a login error and not a network error' do
      expect(handler.login_error_by_sql_state?('28P01')).to be true
      expect(handler.network_error_by_sql_state?('28P01')).to be false
    end
  end
end
