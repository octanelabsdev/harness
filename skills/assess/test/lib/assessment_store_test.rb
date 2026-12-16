# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "minitest/autorun"

require_relative "../../lib/assessment_store"

# Every example here writes to a scratch database file. None may open the toolkit's real store,
# and the after hook fails any example after which that file has changed.
describe(Assess::AssessmentStore) do
  let(:toolkit) { File.expand_path("../..", __dir__) }
  let(:fixture) { File.join(toolkit, "example", "assessment.json") }
  let(:data) { JSON.parse(File.read(fixture)) }
  let(:dir) { Dir.mktmpdir("assessment-store-test") }
  let(:scratch) { File.join(dir, "scratch.db") }
  let(:store) { Assess::AssessmentStore.new(path: scratch) }

  def real_store_state
    path = Assess::AssessmentStore.path({})
    File.exist?(path) ? [File.size(path), File.mtime(path)] : :absent
  end

  before { @real_store_before = real_store_state }

  after do
    FileUtils.remove_entry(dir, true)
    assert_equal(@real_store_before, real_store_state, "the test changed #{Assess::AssessmentStore.path({})}")
  end

  def assessment(hash = data)
    Assess::Assessment.new(hash)
  end

  def rows
    out, = Open3.capture2("sqlite3", "-json", scratch, "SELECT * FROM assessments ORDER BY id;")
    out.strip.empty? ? [] : JSON.parse(out)
  end

  describe "#record" do
    it "returns the id of the row it wrote" do
      assert_equal(1, store.record(project: "acme", assessment: assessment))
    end

    it "writes the ticket, the top line, the kind, the estimate and the date of the data" do
      store.record(project: "acme", assessment: assessment, decision: "Build less.", recorded_at: "2026-12-13T10:00:00Z")

      assert_equal({
        "id" => 1, "project" => "acme", "ticket" => "DS-0000", "recorded_at" => "2026-12-13T10:00:00Z",
        "top_line" => "not_ready", "kind" => "adds", "estimate" => 5, "decision" => "Build less.",
        "data_as_of" => "December 2, 2026",
      }, rows.first.except("data"))
    end

    it "keeps the whole data file, quotes included" do
      store.record(project: "acme", assessment: assessment)

      assert_equal(data, JSON.parse(rows.first["data"]))
    end

    it "refuses an invalid assessment and writes no row" do
      data.delete("flags")

      error = assert_raises(Assess::Assessment::Invalid) { store.record(project: "acme", assessment: assessment) }
      assert_match(/flags: the section is missing/, error.message)
      assert_equal([], rows)
    end

    it "records a file that cannot be assessed with no estimate" do
      short = data.slice("ticket", "data_as_of", "summary", "plain_words", "questions_for_others")
                  .merge("top_line" => "cannot_assess")
      store.record(project: "acme", assessment: assessment(short))

      assert_equal({ "top_line" => "cannot_assess", "kind" => nil, "estimate" => nil },
                   rows.first.slice("top_line", "kind", "estimate"))
    end
  end

  describe "#for_ticket" do
    it "gives two rows for a ticket recorded twice, newest first" do
      store.record(project: "acme", assessment: assessment, recorded_at: "2026-12-13T10:00:00Z")
      data["estimate"]["points"] = 8
      store.record(project: "acme", assessment: assessment, recorded_at: "2026-12-14T10:00:00Z")

      assert_equal([{ "id" => 2, "estimate" => 8 }, { "id" => 1, "estimate" => 5 }],
                   store.for_ticket("acme", "DS-0000").map { |row| row.slice("id", "estimate") })
    end

    it "leaves out the rows of another project" do
      store.record(project: "other", assessment: assessment)

      assert_equal([], store.for_ticket("acme", "DS-0000"))
    end
  end

  describe "#find" do
    it "returns nil when no row has that id" do
      assert_nil(store.find(7))
    end
  end

  # The review tables live in the same file. Creating this table must leave them as they are.
  describe "beside the review tables" do
    it "leaves a table that is already in the file unchanged" do
      Open3.capture2("sqlite3", scratch, "CREATE TABLE reviews (id INTEGER PRIMARY KEY, verdict TEXT); INSERT INTO reviews (verdict) VALUES ('approved');")
      store.record(project: "acme", assessment: assessment)
      out, = Open3.capture2("sqlite3", scratch, "SELECT sql FROM sqlite_master WHERE name = 'reviews'; SELECT * FROM reviews;")

      assert_equal("CREATE TABLE reviews (id INTEGER PRIMARY KEY, verdict TEXT)\n1|approved\n", out)
    end
  end

  describe "the store path" do
    it "is assessments.db in the home folder when the variable is not set" do
      assert_equal(File.expand_path("~/assessments/assessments.db"), Assess::AssessmentStore.path({}))
    end

    it "follows the home folder that ASSESS_HOME names" do
      assert_equal(File.join(dir, "assessments.db"), Assess::AssessmentStore.path("ASSESS_HOME" => dir))
    end

    it "is the file the ASSESS_STORE variable names" do
      assert_equal(scratch, Assess::AssessmentStore.path("ASSESS_STORE" => scratch))
    end
  end

  describe "bin/assess_record" do
    def run_record(*args, json: fixture)
      Open3.capture3({ "ASSESS_STORE" => scratch }, "ruby", File.join(toolkit, "bin", "assess_record"), "--project", "acme", *args, json)
    end

    it "writes to the file ASSESS_STORE names and prints the row id" do
      out, _err, status = run_record("--decision", "Build less.")

      assert_equal([0, "recorded 1  DS-0000  not_ready\n"], [status.exitstatus, out])
      assert_equal([{ "project" => "acme", "ticket" => "DS-0000", "decision" => "Build less." }],
                   rows.map { |row| row.slice("project", "ticket", "decision") })
    end

    it "refuses an invalid file, names the section and writes no row" do
      bad = File.join(dir, "assessment.json")
      File.write(bad, JSON.generate(data.except("findings")))
      _out, err, status = run_record(json: bad)

      assert_equal(1, status.exitstatus)
      assert_match(/findings: the section is missing/, err)
      assert_equal([], File.exist?(scratch) ? rows : [])
    end
  end
end
