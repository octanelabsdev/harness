# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "minitest/autorun"

require_relative "../../lib/assess_checklist"

# The order is the reason this exists: the deep work must not start before the owner has confirmed the
# request. Every example uses a scratch folder and a scratch store.
describe(Assess::AssessChecklist) do
  let(:toolkit) { File.expand_path("../..", __dir__) }
  let(:fixture) { File.join(toolkit, "example", "assessment.json") }
  let(:dir) { Dir.mktmpdir("assess-step-test") }
  let(:store) { Assess::AssessmentStore.new(path: File.join(dir, "store")) }
  let(:checklist) { Assess::AssessChecklist.new(dir, store: store) }

  let(:first_look) do
    { "ticket" => "DS-0000", "linked_tickets" => "DS-0001, DS-0002", "pull_requests" => "none",
      "attachments" => "2 screenshots in attachments/", "architecture_docs" => "01-domain-model-map, 04-gotchas" }
  end
  let(:check_with_owner) do
    { "sentences" => "Servicing wants to skip one payment. Today a developer does it by hand.",
      "questions" => "Does the loan end one day later?\nWho may skip?",
      "answers" => "\"One day later. Managers only.\"" }
  end
  let(:deep_work) do
    { "counts" => "payment changes by developers, last 90 days: SELECT COUNT(*) ...; data as of December 2, 2026",
      "searches" => "grep -rn paused_at app lib: the pause action and the batch only" }
  end

  after { FileUtils.remove_entry(dir, true) }

  def write_page_files(pdf_sheets: 3)
    FileUtils.cp(fixture, File.join(dir, "assessment.json"))
    File.binwrite(File.join(dir, "DS-0000-assessment.pdf"), "%PDF-1.4\n#{"<< /Type /Page >>\n" * pdf_sheets}<< /Type /Pages >>\n")
  end

  def mark_through(step)
    steps = { "first_look" => first_look, "check_with_owner" => check_with_owner, "deep_work" => deep_work,
              "write_page" => {}, "owner_decides" => { "decision" => "\"Build less. Option B.\"" } }
    steps.each do |key, evidence|
      write_page_files if key == "write_page"
      checklist.complete!(key, evidence)
      break if key == step
    end
  end

  def refusal(pattern, &block)
    error = assert_raises(Assess::AssessChecklist::Error, &block)
    assert_match(pattern, error.message)
  end

  describe "#complete!" do
    it "records the evidence of the first look" do
      checklist.complete!("first_look", first_look)

      assert_equal("none", checklist.done.dig("first_look", "evidence", "pull_requests"))
    end

    it "refuses the deep work before the check with the owner, and names the next step" do
      checklist.complete!("first_look", first_look)

      refusal(/cannot mark deep_work: check_with_owner not done yet. Next is check_with_owner/) do
        checklist.complete!("deep_work", deep_work)
      end
    end

    it "refuses the first look with a field left out, and names the field" do
      refusal(/first_look needs pull_requests: The pull request numbers found, or "none"/) do
        checklist.complete!("first_look", first_look.except("pull_requests"))
      end
    end

    it "refuses the check with the owner without the answers" do
      checklist.complete!("first_look", first_look)

      refusal(/check_with_owner needs answers: The owner's reply, quoted/) do
        checklist.complete!("check_with_owner", check_with_owner.merge("answers" => " "))
      end
    end

    it "refuses more than four questions" do
      checklist.complete!("first_look", first_look)
      five = (1..5).map { |n| "Question #{n}?" }.join("\n")

      refusal(/5 questions, the step allows 0 to 4/) do
        checklist.complete!("check_with_owner", check_with_owner.merge("questions" => five))
      end
    end

    it "accepts no questions when the evidence says none" do
      checklist.complete!("first_look", first_look)
      checklist.complete!("check_with_owner", check_with_owner.merge("questions" => "none"))

      assert_equal("deep_work", checklist.pending.first)
    end

    it "refuses a field the step does not have" do
      refusal(/first_look has no field mood/) { checklist.complete!("first_look", first_look.merge("mood" => "fine")) }
    end

    it "refuses a step it does not know" do
      refusal(/unknown step "vibes"/) { checklist.complete!("vibes", {}) }
    end
  end

  # Step 4 is checked, not reported: the script reads the data file and counts the sheets itself.
  describe "write_page" do
    before { mark_through("deep_work") }

    it "is refused when no data file is in the folder" do
      refusal(/no assessment.json in/) { checklist.complete!("write_page", {}) }
    end

    it "is refused when the data file is invalid" do
      write_page_files
      File.write(File.join(dir, "assessment.json"), "{}")

      refusal(/top_line: must be one of/) { checklist.complete!("write_page", {}) }
    end

    it "is refused when the PDF has four sheets" do
      write_page_files(pdf_sheets: 4)

      refusal(/has 4 sheets, needs exactly 3/) { checklist.complete!("write_page", {}) }
    end

    it "is refused when the PDF is older than the data file" do
      write_page_files
      File.utime(Time.now - 60, Time.now - 60, File.join(dir, "DS-0000-assessment.pdf"))

      refusal(%r{older than assessment.json. Run bin/assess_page again}) { checklist.complete!("write_page", {}) }
    end

    it "records what it checked" do
      write_page_files
      checklist.complete!("write_page", {})

      assert_equal({ "checked" => "assessment.json is valid. DS-0000-assessment.pdf has 3 sheets." },
                   checklist.done.dig("write_page", "evidence"))
    end
  end

  describe "hand_over" do
    let(:hand_over) { { "record" => "DS-0000/records/2026-12-13T100000Z", "architecture_docs" => "none", "core_areas" => "none" } }

    before { mark_through("owner_decides") }

    it "is refused when no record has that id" do
      refusal(%r{no recorded assessment has id DS-0000/records/2026-12-13T100000Z. Run bin/assess_record}) do
        checklist.complete!("hand_over", hand_over)
      end
    end

    it "is refused when the record is for another ticket" do
      other = JSON.parse(File.read(fixture))
      other["ticket"]["key"] = "DS-0009"
      id = store.record(project: "acme", assessment: Assess::Assessment.new(other))

      refusal(%r{record #{id} is for DS-0009, not DS-0000}) { checklist.complete!("hand_over", hand_over.merge("record" => id)) }
    end

    it "completes the checklist when the record is for this ticket" do
      id = store.record(project: "acme", assessment: Assess::Assessment.load(fixture))
      checklist.complete!("hand_over", hand_over.merge("record" => id))

      assert(checklist.complete?, "the checklist is not complete after hand_over")
    end
  end

  describe "bin/assess_step" do
    def run_step(*args)
      env = { "ASSESS_STORE" => File.join(dir, "store") }
      Open3.capture3(env, "ruby", File.join(toolkit, "bin", "assess_step"), "--dir", dir, *args)
    end

    it "refuses step 3 before step 2 and exits non-zero" do
      run_step("first_look", *first_look.map { |field, text| "#{field}=#{text}" })
      _out, err, status = run_step("deep_work", "counts=none", "searches=none")

      assert_equal([1, "assess_step: cannot mark deep_work: check_with_owner not done yet. Next is check_with_owner.\n"],
                   [status.exitstatus, err])
    end

    it "says what the next step needs" do
      run_step("first_look", *first_look.map { |field, text| "#{field}=#{text}" })
      out, _err, status = run_step("--next")

      assert_equal(0, status.exitstatus)
      assert_match(/\Anext   check_with_owner  --  Check with the owner\nneeds  sentences: .*\n       questions: .*\n       answers: /, out)
    end

    it "reports the outstanding steps and exits non-zero until all are done" do
      out, _err, status = run_step

      assert_equal([1, "6 outstanding: first_look, check_with_owner, deep_work, write_page, owner_decides, hand_over\n"],
                   [status.exitstatus, out.lines.last])
    end
  end
end
