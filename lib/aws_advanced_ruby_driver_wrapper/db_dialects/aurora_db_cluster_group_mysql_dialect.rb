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

require_relative 'rds_mysql_dialect'

module AwsAdvancedRubyDriverWrapper
  module DbDialects
    # Suitable for the routing endpoints of an Aurora MySQL DB cluster group.
    #
    # The router forwards each statement on a mapped database to a member cluster, so a probe
    # describes the member rather than the router. There are no update candidates, and the host
    # list stays the routing endpoint instead of a member's instances.
    class AuroraDbClusterGroupMysqlDialect < RdsMysqlDialect
      def dialect_update_candidates
        []
      end
    end
  end
end
