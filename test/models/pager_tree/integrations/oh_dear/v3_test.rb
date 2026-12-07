require "test_helper"

module PagerTree::Integrations
  class OhDear::V3Test < ActiveSupport::TestCase
    include Integrateable

    setup do
      @integration = pager_tree_integrations_integrations(:oh_dear_v3)

      monitor = {
        id: 1,
        url: "https://yoursite.tld",
        uses_https: true,
        sort_url: "yoursite.tld",
        label: "my-site",
        team_id: 1,
        latest_run_date: "2018-03-12 20:27:34",
        summarized_check_result: "failed"
      }

      # https://ohdear.app/docs/tools-and-sdks/webhooks#uptime-monitor-downtime-detected
      @uptime_failed_request = {
        uuid: "d8e4e4c2-9f0a-4c49-8a7e-3b0f1d6a1a11",
        type: "httpUptimeCheckFailedNotification",
        date_time: "20180312092737",
        result_url: "https://ohdear.app/monitors/1/checks/10988/report",
        monitor: monitor,
        site: monitor,
        run: {
          id: 19830466,
          check_id: 10988,
          parameters: nil,
          result: "failed",
          result_payload: {
            checkerResult1: {
              checkerServer: {name: "fra-1", city: "Frankfurt", country: "Germany", ip: "1.2.3.4"},
              checkUrl: "https://yoursite.tld",
              error: {type: "curl", errorNumber: 6, description: "Could not resolve host: yoursite.tld"}
            },
            checkerResult2: {
              checkerServer: {name: "nyc-1", city: "New York", country: "United States", ip: "5.6.7.8"},
              checkUrl: "https://yoursite.tld",
              error: {type: "curl", errorNumber: 6, description: "Could not resolve host: yoursite.tld"}
            }
          }
        }
      }.with_indifferent_access

      @uptime_recovered_request = @uptime_failed_request.deep_dup
      @uptime_recovered_request[:type] = "httpUptimeCheckRecoveredNotification"
      @uptime_recovered_request[:run][:result] = "succeeded"
      @uptime_recovered_request[:run][:result_payload] = {checkerResult1: {error: []}}

      @uptime_warning_request = @uptime_recovered_request.deep_dup
      @uptime_warning_request[:run][:result] = "warning"

      @certificate_request = {
        type: "certificateUnhealthyNotification",
        date_time: "20180312092737",
        monitor: monitor,
        run: {
          result: "failed",
          result_payload: {
            issues: {coversWrongDomain: "Certificate does not cover yoursite.tld"}
          }
        }
      }.with_indifferent_access

      @certificate_fixed_request = @certificate_request.deep_dup
      @certificate_fixed_request[:type] = "certificateFixedNotification"

      @cron_request = {
        uuid: "860e04a8-2025-4793-a45c-c9ad71710cf2",
        type: "cronFailedNotification",
        monitor: monitor,
        cron_check_definition: {
          id: 5,
          uuid: "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
          name: "database-backup",
          description: "Nightly database backup job"
        },
        cron_check_log_item: {
          type: "pingFailed",
          meta: {exit_code: 1, failure_message: "Disk full"}
        }
      }.with_indifferent_access

      @monitor_added_request = {type: "monitorAddedNotification", monitor: monitor}.with_indifferent_access
      @certificate_changed_request = @certificate_request.deep_dup.merge(type: "certificateHasChangedNotification")
      @unknown_request = @certificate_request.deep_dup.merge(type: "baaadNotification")
      @no_monitor_request = @uptime_failed_request.deep_dup.except(:monitor, :site)
    end

    test "sanity" do
      assert @integration.adapter_supports_incoming?
      assert @integration.adapter_incoming_can_defer?
      assert_not @integration.adapter_supports_outgoing?
      assert @integration.adapter_show_alerts?
      assert @integration.adapter_show_logs?
      assert_not @integration.adapter_show_outgoing_webhook_delivery?
    end

    test "adapter_actions" do
      {
        @uptime_failed_request => :create,
        @uptime_recovered_request => :resolve,
        @uptime_warning_request => :other,
        @certificate_request => :create,
        @certificate_fixed_request => :resolve,
        @cron_request => :create,
        @monitor_added_request => :other,
        @certificate_changed_request => :other,
        @unknown_request => :other,
        @no_monitor_request => :other
      }.each do |request, expected|
        @integration.adapter_incoming_request_params = request
        assert_equal expected, @integration.adapter_action, "expected #{request[:type]} (#{request.dig(:run, :result)}) to be #{expected}"
      end
    end

    test "adapter_actions_uptime_monitor_types" do
      %w[http tcp ping].each do |prefix|
        @integration.adapter_incoming_request_params = @uptime_failed_request.merge(type: "#{prefix}UptimeCheckFailedNotification")
        assert_equal :create, @integration.adapter_action
        assert_equal "1_uptime", @integration.adapter_thirdparty_id

        @integration.adapter_incoming_request_params = @uptime_recovered_request.merge(type: "#{prefix}UptimeCheckRecoveredNotification")
        assert_equal :resolve, @integration.adapter_action
        assert_equal "1_uptime", @integration.adapter_thirdparty_id
      end
    end

    test "adapter_thirdparty_id" do
      @integration.adapter_incoming_request_params = @uptime_failed_request
      assert_equal "1_uptime", @integration.adapter_thirdparty_id

      @integration.adapter_incoming_request_params = @uptime_recovered_request
      assert_equal "1_uptime", @integration.adapter_thirdparty_id

      @integration.adapter_incoming_request_params = @certificate_request
      assert_equal "1_certificate", @integration.adapter_thirdparty_id

      @integration.adapter_incoming_request_params = @certificate_fixed_request
      assert_equal "1_certificate", @integration.adapter_thirdparty_id

      @integration.adapter_incoming_request_params = @cron_request
      assert_equal "1_cron_a1b2c3d4-e5f6-7890-abcd-ef1234567890", @integration.adapter_thirdparty_id
    end

    test "adapter_thirdparty_id_falls_back_to_site" do
      @integration.adapter_incoming_request_params = @uptime_failed_request.deep_dup.except(:monitor)
      assert_equal "1_uptime", @integration.adapter_thirdparty_id
      assert_equal :create, @integration.adapter_action
    end

    test "adapter_process_create_uptime" do
      @integration.adapter_incoming_request_params = @uptime_failed_request

      true_alert = Alert.new(
        title: "my-site - Uptime check failed",
        description: [
          "Oh Dear reported <b>httpUptimeCheckFailedNotification</b> for https://yoursite.tld.",
          "Frankfurt, Germany: Could not resolve host: yoursite.tld",
          "New York, United States: Could not resolve host: yoursite.tld",
          "<a href='https://ohdear.app/monitors/1/checks/10988/report' target='_blank'>View in Oh Dear</a>"
        ].join("<br/>"),
        urgency: nil,
        thirdparty_id: "1_uptime",
        dedup_keys: [],
        additional_data: [
          AdditionalDatum.new(format: "link", label: "URL", value: "https://yoursite.tld"),
          AdditionalDatum.new(format: "text", label: "Check", value: "uptime"),
          AdditionalDatum.new(format: "text", label: "Result", value: "failed"),
          AdditionalDatum.new(format: "link", label: "Oh Dear Report", value: "https://ohdear.app/monitors/1/checks/10988/report")
        ]
      )

      assert_equal true_alert.as_json, @integration.adapter_process_create.as_json
    end

    test "adapter_process_create_certificate" do
      @integration.adapter_incoming_request_params = @certificate_request

      true_alert = Alert.new(
        title: "my-site - Certificate unhealthy",
        description: [
          "Oh Dear reported <b>certificateUnhealthyNotification</b> for https://yoursite.tld.",
          "Certificate does not cover yoursite.tld"
        ].join("<br/>"),
        urgency: nil,
        thirdparty_id: "1_certificate",
        dedup_keys: [],
        additional_data: [
          AdditionalDatum.new(format: "link", label: "URL", value: "https://yoursite.tld"),
          AdditionalDatum.new(format: "text", label: "Check", value: "certificate"),
          AdditionalDatum.new(format: "text", label: "Result", value: "failed")
        ]
      )

      assert_equal true_alert.as_json, @integration.adapter_process_create.as_json
    end

    test "adapter_process_create_cron" do
      @integration.adapter_incoming_request_params = @cron_request

      true_alert = Alert.new(
        title: "my-site - Scheduled task failed: database-backup",
        description: [
          "Oh Dear reported <b>cronFailedNotification</b> for https://yoursite.tld.",
          "Disk full",
          "Nightly database backup job"
        ].join("<br/>"),
        urgency: nil,
        thirdparty_id: "1_cron_a1b2c3d4-e5f6-7890-abcd-ef1234567890",
        dedup_keys: [],
        additional_data: [
          AdditionalDatum.new(format: "link", label: "URL", value: "https://yoursite.tld"),
          AdditionalDatum.new(format: "text", label: "Check", value: "cron"),
          AdditionalDatum.new(format: "text", label: "Scheduled Task", value: "database-backup")
        ]
      )

      assert_equal true_alert.as_json, @integration.adapter_process_create.as_json
    end

    test "adapter_process_create_escapes_html" do
      request = @certificate_request.deep_dup
      request[:run][:result_payload][:issues] = {bad: "<script>alert(1)</script>"}
      @integration.adapter_incoming_request_params = request

      description = @integration.adapter_process_create.description
      assert_not_includes description, "<script>"
      assert_includes description, "&lt;script&gt;"
    end

    test "adapter_should_block_incoming_without_secret" do
      body = @uptime_failed_request.to_json
      assert_not @integration.adapter_should_block_incoming?(_request(body, nil))
      assert_not @integration.adapter_should_block_incoming?(_request(body, "garbage"))
    end

    test "adapter_should_block_incoming_with_secret" do
      @integration.option_webhook_signing_secret = "s3cr3t"
      body = @uptime_failed_request.to_json
      signature = OpenSSL::HMAC.hexdigest("SHA256", "s3cr3t", body)

      assert_not @integration.adapter_should_block_incoming?(_request(body, signature))
      assert_not @integration.adapter_should_block_incoming?(_request(body, signature.upcase))
      assert @integration.adapter_should_block_incoming?(_request(body, nil))
      assert @integration.adapter_should_block_incoming?(_request(body, "garbage"))
      assert @integration.adapter_should_block_incoming?(_request(body + " ", signature))
      assert @integration.adapter_should_block_incoming?(_request(body, OpenSSL::HMAC.hexdigest("SHA256", "wrong", body)))
    end

    private

    def _request(body, signature)
      headers = {}
      headers["OhDear-Signature"] = signature unless signature.nil?
      Struct.new(:headers, :raw_post).new(headers, body)
    end
  end
end
