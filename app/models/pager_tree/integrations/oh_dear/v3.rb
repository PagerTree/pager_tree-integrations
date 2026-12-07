module PagerTree::Integrations
  # https://ohdear.app/docs/tools-and-sdks/webhooks
  class OhDear::V3 < Integration
    OPTIONS = [
      {key: :webhook_signing_secret, type: :string, default: nil}
    ]
    store_accessor :options, *OPTIONS.map { |x| x[:key] }.map(&:to_s), prefix: "option"

    # Uptime events are prefixed with the monitor type (http, tcp, ping), e.g. httpUptimeCheckFailedNotification
    UPTIME_EVENT_REGEX = /\A(?:http|tcp|ping)?UptimeCheck(Failed|Recovered)Notification\z/i

    # event type => [check category, action, human readable title]
    # Events not listed here (monitorAddedNotification, certificateHasChangedNotification, dnsRecordsChangedNotification, ...) are ignored (:other)
    EVENTS = {
      "performanceThresholdExceededNotification" => ["performance", :create, "Performance threshold exceeded"],
      "performanceDeltaExceededNotification" => ["performance", :create, "Performance degraded"],
      "performanceThresholdRecoveredNotification" => ["performance", :resolve, "Performance recovered"],
      "brokenLinksFoundNotification" => ["broken_links", :create, "Broken links found"],
      "brokenLinksFixedNotification" => ["broken_links", :resolve, "Broken links fixed"],
      "mixedContentFoundNotification" => ["mixed_content", :create, "Mixed content found"],
      "mixedContentFixedNotification" => ["mixed_content", :resolve, "Mixed content fixed"],
      "certificateExpiresSoonNotification" => ["certificate", :create, "Certificate expires soon"],
      "certificateUnhealthyNotification" => ["certificate", :create, "Certificate unhealthy"],
      "certificateFixedNotification" => ["certificate", :resolve, "Certificate fixed"],
      "dnsIssuesFoundNotification" => ["dns", :create, "DNS issues found"],
      "dnsIssuesFixedNotification" => ["dns", :resolve, "DNS issues fixed"],
      "cronFailedNotification" => ["cron", :create, "Scheduled task failed"],
      "cronNotExecutedOnTimeNotification" => ["cron", :create, "Scheduled task did not run on time"],
      "applicationHealthProblemDetectedNotification" => ["application_health", :create, "Application health problem detected"],
      "applicationHealthClientErrorNotification" => ["application_health", :create, "Application health check could not be performed"],
      "applicationHealthResultsTooOldNotification" => ["application_health", :create, "Application health results too old"],
      "applicationHealthProblemFixedNotification" => ["application_health", :resolve, "Application health problem fixed"],
      "sitemapIssuesFoundNotification" => ["sitemap", :create, "Sitemap issues found"],
      "sitemapIssuesFixedNotification" => ["sitemap", :resolve, "Sitemap issues fixed"],
      "dnsBlocklistIssuesFoundNotification" => ["dns_blocklist", :create, "Domain found on DNS blocklist"],
      "dnsBlocklistIssuesFixedNotification" => ["dns_blocklist", :resolve, "DNS blocklist issues fixed"],
      "domainIssuesFoundNotification" => ["domain", :create, "Domain issues found"],
      "domainIssuesFixedNotification" => ["domain", :resolve, "Domain issues fixed"],
      "lighthouseIssuesDetectedNotification" => ["lighthouse", :create, "Lighthouse issues detected"],
      "lighthouseIssuesFixedNotification" => ["lighthouse", :resolve, "Lighthouse issues fixed"],
      "aiCheckFailedNotification" => ["ai", :create, "AI check failed"],
      "aiCheckSucceededNotification" => ["ai", :resolve, "AI check succeeded"]
    }.freeze

    validates :option_webhook_signing_secret, length: {maximum: 255}, allow_blank: true

    after_initialize do
    end

    # https://ohdear.app/docs/tools-and-sdks/webhooks
    # OhDear-Signature is the lowercase hex HMAC-SHA256 of the raw request body, keyed with the team's webhook signing secret.
    def adapter_should_block_incoming?(request)
      return false if option_webhook_signing_secret.blank?

      signature = request.headers["OhDear-Signature"].to_s
      return true if signature.blank?

      body = request.respond_to?(:raw_post) ? request.raw_post : request.body.read
      digest = OpenSSL::HMAC.hexdigest("SHA256", option_webhook_signing_secret, body.to_s)
      !ActiveSupport::SecurityUtils.secure_compare(digest, signature.downcase)
    end

    def adapter_supports_incoming?
      true
    end

    def adapter_supports_outgoing?
      false
    end

    def adapter_incoming_can_defer?
      true
    end

    def adapter_thirdparty_id
      key = [_monitor_id, _category]
      key << _cron_check_uuid if _category == "cron"
      key.compact_blank.join("_")
    end

    def adapter_action
      return :other if _monitor_id.blank? || _event.nil?

      action = _event[1]

      # A recovered uptime run can come back as "warning" (partial connectivity). Keep the alert open in that case.
      action = :other if action == :resolve && _category == "uptime" && _run_result == "warning"

      action
    end

    def adapter_process_create
      Alert.new(
        title: _title,
        description: _description,
        thirdparty_id: adapter_thirdparty_id,
        dedup_keys: [],
        additional_data: _additional_datums
      )
    end

    private

    def _params
      adapter_incoming_request_params || {}
    end

    def _type
      _params.dig("type").to_s
    end

    def _event
      if (match = UPTIME_EVENT_REGEX.match(_type))
        if match[1].casecmp?("failed")
          ["uptime", :create, "Uptime check failed"]
        else
          ["uptime", :resolve, "Uptime check recovered"]
        end
      else
        EVENTS[_type]
      end
    end

    def _category
      _event&.dig(0)
    end

    def _monitor
      _params.dig("monitor") || _params.dig("site") || {}
    end

    def _monitor_id
      _monitor.dig("id")
    end

    def _monitor_url
      _monitor.dig("url")
    end

    def _monitor_name
      _monitor.dig("label").presence || _monitor_url.presence || "Monitor #{_monitor_id}"
    end

    def _run_result
      _params.dig("run", "result")
    end

    def _cron_check_definition
      _params.dig("cron_check_definition") || {}
    end

    def _cron_check_uuid
      _cron_check_definition.dig("uuid")
    end

    def _cron_check_name
      _cron_check_definition.dig("name")
    end

    def _result_url
      _params.dig("result_url")
    end

    def _title
      event_title = _event&.dig(2) || _type
      event_title = "#{event_title}: #{_cron_check_name}" if _category == "cron" && _cron_check_name.present?
      "#{_monitor_name} - #{event_title}"
    end

    def _description
      lines = ["Oh Dear reported <b>#{ERB::Util.html_escape(_type)}</b> for #{ERB::Util.html_escape(_monitor_url.presence || _monitor_name)}."]
      lines.concat(_detail_messages.map { |m| ERB::Util.html_escape(m) })
      lines << "<a href='#{ERB::Util.html_escape(_result_url)}' target='_blank'>View in Oh Dear</a>" if _result_url.present?
      lines.join("<br/>")
    end

    def _detail_messages
      payload = _params.dig("run", "result_payload")
      payload = {} unless payload.is_a?(Hash)
      messages = []

      case _category
      when "uptime"
        payload.each_value do |checker|
          next unless checker.is_a?(Hash)
          error = checker.dig("error", "description") if checker["error"].is_a?(Hash)
          next if error.blank?
          location = [checker.dig("checkerServer", "city"), checker.dig("checkerServer", "country")].compact_blank.join(", ")
          messages << (location.present? ? "#{location}: #{error}" : error)
        end
      when "certificate"
        issues = payload["issues"]
        messages.concat(issues.values.map(&:to_s)) if issues.is_a?(Hash)
      when "cron"
        messages << _params.dig("cron_check_log_item", "meta", "failure_message")
        messages << _cron_check_definition.dig("description")
      when "broken_links"
        new_links = _params.dig("newBrokenLinks")
        messages << "#{new_links.size} new broken link(s) found" if new_links.is_a?(Array) && new_links.any?
      end

      messages.compact_blank.uniq
    end

    def _additional_datums
      [
        AdditionalDatum.new(format: "link", label: "URL", value: _monitor_url),
        AdditionalDatum.new(format: "text", label: "Check", value: _category),
        AdditionalDatum.new(format: "text", label: "Result", value: _run_result),
        AdditionalDatum.new(format: "text", label: "Scheduled Task", value: _cron_check_name),
        AdditionalDatum.new(format: "link", label: "Oh Dear Report", value: _result_url)
      ].select { |d| d.value.present? }
    end
  end
end
