# frozen_string_literal: true

require "erb"
require "open3"

require_relative "assessment"
require_relative "home"

# The three sheets, built from one assessment. The layout and every fixed label live in
# template/page.html.erb and page.css; this class hands the template its data in page order
# and prints the result with headless Chrome.
#
# The sheet count is the gate. Each sheet ends with a page break, so a section that runs over
# makes a fourth sheet, and print! refuses it. The fix is always shorter data, never smaller type.
module Assess
  class AssessmentPage
    class Error < StandardError; end

    TEMPLATE_DIR = File.join(ROOT, "template")
    TEMPLATE = File.join(TEMPLATE_DIR, "page.html.erb")
    STYLESHEET = File.join(TEMPLATE_DIR, "page.css")
    DEFAULT_CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    SHEETS = 3

    TOP_LINES = { "ready" => "Ready to plan.", "not_ready" => "Not ready to plan." }.freeze
    KINDS = {
      "adds" => "Adds something new",
      "changes" => "Changes something that exists",
      "removes" => "Removes something",
      "fixes" => "Fixes something broken",
    }.freeze
    TAGS = { "read" => "Read", "inferred" => "Inferred", "from_owner" => "From you" }.freeze
    WHERE = { "read" => "Where:", "inferred" => "Why I think so:", "from_owner" => "Where:" }.freeze
    SLOTS = { "blocks" => "Blocks", "decide" => "Decide", "can_wait" => "Can wait" }.freeze
    RINGS = {
      "changed" => "Changed", "code" => "Code that uses it", "people" => "People",
      "other_apps" => "Other apps and reports",
    }.freeze

    include ERB::Util

    def self.chrome = ENV.fetch("ASSESS_CHROME", DEFAULT_CHROME)

    # Chrome writes each page as its own object, so the count needs no PDF tool. Zero means the
    # file is not what Chrome writes, and the caller treats that as a failure, not as a pass.
    def self.sheets(pdf_path)
      File.binread(pdf_path).scan(%r{/Type\s*/Page\b}).size
    end

    def initialize(assessment)
      @assessment = assessment
      @data = assessment.data
    end

    def html
      raise Error, "cannot_assess has no page. The step ends with one question for one named person." if @assessment.cannot_assess?

      ERB.new(File.read(TEMPLATE), trim_mode: "-").result(binding)
    end

    # Writes <KEY>-assessment.html and .pdf into dir. Returns the PDF path.
    def print!(dir)
      base = File.join(dir, "#{@data.dig("ticket", "key")}-assessment")
      File.write("#{base}.html", html)
      run_chrome("#{base}.html", "#{base}.pdf")

      count = self.class.sheets("#{base}.pdf")
      raise Error, "#{base}.pdf has #{count} sheets, needs exactly #{SHEETS}. Shorten the data. Do not change the layout." unless count == SHEETS

      "#{base}.pdf"
    end

    private

    def run_chrome(html_path, pdf_path)
      chrome = self.class.chrome
      raise Error, "Chrome not found at #{chrome}. Set ASSESS_CHROME to the path of a Chrome binary." unless File.executable?(chrome)

      File.delete(pdf_path) if File.exist?(pdf_path)
      _out, err, status = Open3.capture3(chrome, "--headless", "--disable-gpu", "--no-pdf-header-footer",
                                         "--print-to-pdf=#{pdf_path}", file_url(html_path))
      # Chrome 159 can exit 2 after it has written the whole file ("Teardown watchdog expired"),
      # so the new file, not the exit code, says whether it printed. print! counts its sheets next.
      return if File.exist?(pdf_path) && File.binread(pdf_path, 5) == "%PDF-"

      raise Error, "Chrome did not write #{pdf_path} (exit #{status.exitstatus}): #{err.lines.last.to_s.strip}"
    end

    # A "#" or a space in the path (a home folder in a notes vault, say) must not end the URL early.
    def file_url(path) = "file://#{File.expand_path(path).split("/").map { |part| ERB::Util.url_encode(part) }.join("/")}"

    # --- What the template reads -----------------------------------------------------------

    def stylesheet = File.read(STYLESHEET)
    def ticket = @data["ticket"]
    def top_line = @data["top_line"]
    def option = @data.dig("effort", "option")

    def meta
      [
        ("Filed by #{[ticket["filed_by"], ticket["filed_on"]].compact.join(", ")}" if ticket["filed_by"]),
        ("Status: #{ticket["status"]}" if ticket["status"]),
        "Assessed #{ticket["assessed_on"]}",
      ].compact
    end

    # Built from the sections it names, so the line cannot disagree with them.
    def summary_cells
      {
        "Blast radius" => @data.dig("blast_radius", "grade").capitalize,
        "Flags" => flags_raised,
        "Edge cases" => by_grade(@data["edge_cases"]),
        "Blind spots" => by_grade(@data["blind_spots"]),
        "Estimate" => "#{estimate_words}, AI-assisted",
      }
    end

    def flags_raised
      raised = @data["flags"].select { |flag| flag["answer"] == "yes" }
      return "None" if raised.empty?

      "#{raised.size}: #{raised.map { |flag| Assessment::FLAGS.fetch(flag["row"]).downcase }.join(", ")}"
    end

    def by_grade(rows)
      counts = Assessment::GRADES.filter_map do |grade|
        count = rows.count { |row| row["grade"] == grade }
        "#{count} #{grade}" unless count.zero?
      end
      counts.empty? ? "None" : counts.join(", ")
    end

    def graded(rows) = rows.sort_by.with_index { |row, index| [Assessment::GRADES.index(row["grade"]), index] }

    def questions
      @data["questions_for_owner"].sort_by.with_index { |row, index| [Assessment::SLOTS.index(row["slot"]), index] }
    end

    def questions_note
      return "None." if questions.empty?

      questions.any? { |row| row["slot"] == "blocks" } ? "The ones that block come first." : "Nothing blocks."
    end

    def where(finding)
      parts = [finding["where"], ("Data as of #{finding["data_as_of"]}." if finding["data_as_of"])].compact
      parts.empty? ? nil : "#{WHERE.fetch(finding["tag"])} #{parts.join(" ")}"
    end

    def points = @assessment.points
    def pieces = @data["pieces"]

    def estimate_words
      words = "#{points} #{points == 1 ? "point" : "points"}"
      pieces ? "#{words} in #{pieces.size} #{pieces.size == 1 ? "ticket" : "tickets"}" : words
    end
  end
end
