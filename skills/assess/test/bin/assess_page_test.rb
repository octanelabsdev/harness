# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "minitest/autorun"

require_relative "../../lib/assessment_page"

# The page is three sheets, always. The sheet count is the gate: content that runs to a fourth
# sheet is shortened in the data, never by a change to the layout. The fixture is a made-up ticket.
describe("bin/assess_page") do
  let(:toolkit) { File.expand_path("../..", __dir__) }
  let(:fixture) { File.join(toolkit, "example", "assessment.json") }
  let(:dir) { Dir.mktmpdir("assess-page-test") }
  let(:json) { File.join(dir, "assessment.json") }
  let(:data) { JSON.parse(File.read(fixture)) }

  after { FileUtils.remove_entry(dir, true) }

  def write(hash)
    File.write(json, JSON.pretty_generate(hash))
  end

  def run_page(env = {})
    Open3.capture3(env, "ruby", File.join(toolkit, "bin", "assess_page"), json)
  end

  describe Assess::AssessmentPage do
    let(:html) { Assess::AssessmentPage.new(Assess::Assessment.new(data)).html }

    def text_of(html)
      html.sub(%r{<style>.*?</style>}m, "").gsub(/<[^>]+>/, " ").squeeze(" ")
    end

    it "escapes a space and a # in the path it hands Chrome" do
      page = Assess::AssessmentPage.new(Assess::Assessment.new(data))

      assert_equal("file:///notes/My%20Vault/FIZZY-1805/a%23b-assessment.html",
                   page.send(:file_url, "/notes/My Vault/FIZZY-1805/a#b-assessment.html"))
    end

    it "highlights exactly one kind of request, the one in the data" do
      assert_equal([["Adds something new"]], html.scan(%r{<span class="on">([^<]+)</span>}))
    end

    it "builds the summary line from the sections, so it cannot disagree with them" do
      assert_includes(text_of(html),
                      "Blast radius Medium Flags 3: money, database structure, core logic Edge cases 2 high, 1 medium, 1 low " \
                      "Blind spots 1 high, 1 medium, 1 low Estimate 5 points, AI-assisted")
    end

    it "puts the questions that block first, whatever their order in the data" do
      slots = html.scan(%r{<span class="pill slot-(\w+)">}).flatten

      assert_equal(%w[blocks decide can_wait], slots)
    end

    it "sorts the blind spots by grade" do
      titles = html.scan(%r{<div class="spot-head"><b>\d</b>([^<]+)<}).flatten.map(&:strip)

      assert_equal([
        "The nightly batch puts a skipped payment back.",
        "The ticket asks for two things that cannot both be true.",
        "The loan page already has a way to stop payments.",
      ], titles)
    end

    it "names the date of the data beside each count" do
      assert_includes(text_of(html), "a count of payment changes with a developer as the user, on the local copy. Data as of December 2, 2026.")
    end

    it "escapes the data, so text from a ticket cannot change the layout" do
      data["plain_words"]["text"] = "<script>alert(1)</script>"

      assert_includes(html, "&lt;script&gt;alert(1)&lt;/script&gt;")
    end

    describe "with an epic" do
      before do
        data["pieces"] = [
          { "name" => "Send at submit", "app" => "Direct", "points" => 5, "text" => "Made up." },
          { "name" => "Check the rules", "app" => "Lending", "points" => 8, "text" => "Made up." },
        ]
        data["effort"] = { "option" => "B" }
        data["estimate"] = { "argument" => "Made up." }
      end

      it "prints each piece of work with its points" do
        assert_includes(html, "Check the rules")
        assert_includes(html, "Send at submit")
      end

      it "prints the total of the pieces as the estimate" do
        assert_includes(html, "13 points in 2 tickets")
      end
    end

    it "carries its stylesheet inside the page, so the file opens by itself" do
      assert(html.include?("@page{size:letter portrait") || html.include?("@page {"), "the page has no inline @page rule")
    end
  end

  describe "refusals before any printing" do
    it "refuses an invalid data file and names the section" do
      data.delete("flags")
      write(data)
      _out, err, status = run_page

      assert_equal(1, status.exitstatus)
      assert_match(/flags: the section is missing/, err)
    end

    it "refuses cannot_assess, because that step ends with a question and no page" do
      write(data.slice("ticket", "data_as_of", "summary", "plain_words", "questions_for_others")
                .merge("top_line" => "cannot_assess"))
      _out, err, status = run_page

      assert_equal(1, status.exitstatus)
      assert_match(/cannot_assess has no page/, err)
    end

    # A gate must notice when its own tool cannot run.
    it "fails with a clear message when Chrome is not there" do
      write(data)
      _out, err, status = run_page("ASSESS_CHROME" => File.join(dir, "no-such-chrome"))

      assert_equal(1, status.exitstatus)
      assert_match(/Chrome not found at .*no-such-chrome.*ASSESS_CHROME/m, err)
    end
  end

  # A stand-in for Chrome: it writes the given text to the --print-to-pdf path, then exits.
  describe "what Chrome leaves behind" do
    def fake_chrome(writes:, exit_code:)
      path = File.join(dir, "fake-chrome")
      File.write(path, <<~SH)
        #!/bin/sh
        for a in "$@"; do case "$a" in --print-to-pdf=*) out="${a#--print-to-pdf=}";; esac; done
        #{writes ? "printf '#{writes}' > \"$out\"" : ":"}
        echo "Teardown watchdog expired; recording dump and terminating" >&2
        exit #{exit_code}
      SH
      File.chmod(0o755, path)
      path
    end

    it "prints the page when Chrome writes the PDF and then exits 2, as Chrome 159 does" do
      write(data)
      chrome = fake_chrome(writes: '%%PDF-1.4\n/Type /Page\n/Type /Page\n/Type /Page\n', exit_code: 2)
      out, err, status = run_page("ASSESS_CHROME" => chrome)

      assert_equal(0, status.exitstatus, err)
      assert_match(/\A3 sheets  .*DS-0000-assessment\.pdf\n\z/, out)
    end

    it "fails and shows Chrome's last words when Chrome writes no PDF" do
      write(data)
      _out, err, status = run_page("ASSESS_CHROME" => fake_chrome(writes: nil, exit_code: 2))

      assert_equal(1, status.exitstatus)
      assert_match(/Chrome did not write .*DS-0000-assessment\.pdf \(exit 2\): Teardown watchdog expired/, err)
    end

    it "fails when Chrome exits 0 but the file is not a PDF" do
      write(data)
      _out, err, status = run_page("ASSESS_CHROME" => fake_chrome(writes: "oops", exit_code: 0))

      assert_equal(1, status.exitstatus)
      assert_match(/Chrome did not write .*DS-0000-assessment\.pdf \(exit 0\)/, err)
    end
  end

  describe "printing with headless Chrome" do
    before do
      chrome = Assess::AssessmentPage.chrome
      skip("Chrome not found at #{chrome}. Set ASSESS_CHROME to run the printing tests.") unless File.executable?(chrome)
    end

    it "renders the fixture to exactly three sheets" do
      write(data)
      out, _err, status = run_page

      assert_equal(0, status.exitstatus)
      assert_match(/\A3 sheets  .*DS-0000-assessment\.pdf\n\z/, out)
      assert_equal(3, Assess::AssessmentPage.sheets(File.join(dir, "DS-0000-assessment.pdf")))
    end

    it "exits non-zero when the content overflows to a fourth sheet" do
      data["findings"] *= 3
      write(data)
      _out, err, status = run_page

      assert_equal(1, status.exitstatus)
      assert_match(/4 sheets, needs exactly 3\. Shorten the data/, err)
    end
  end
end
