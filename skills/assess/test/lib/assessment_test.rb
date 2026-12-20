# frozen_string_literal: true

require "json"
require "tmpdir"
require "minitest/autorun"

require_relative "../../lib/assessment"

# The validator is the gate between the skill's data and the fixed page. Each refusal names the
# section, so the skill can fix the data and never the layout. The fixture is a made-up ticket.
describe(Assess::Assessment) do
  let(:fixture) { File.expand_path("../../example/assessment.json", __dir__) }
  let(:data) { JSON.parse(File.read(fixture)) }

  def problems(hash)
    Assess::Assessment.new(hash).problems
  end

  describe "#problems" do
    it "finds none in a complete data file" do
      assert_equal([], problems(data))
    end

    it "refuses a ticket key with a space or a #, and shows the key form" do
      data["ticket"]["key"] = "Fizzy #1805"

      assert_equal(["ticket: key \"Fizzy #1805\" must be letters, digits, dots, dashes or underscores. " \
                    "Write a tracker's number as PREFIX-<number>: \"Fizzy #1805\" is FIZZY-1805."], problems(data))
    end

    it "names the section that is missing" do
      data.delete("blind_spots")

      assert_equal(["blind_spots: the section is missing"], problems(data))
    end

    it "refuses a finding with no tag" do
      data["findings"][1].delete("tag")

      assert_equal(["findings 2: tag must be one of read, inferred, from_owner; got nil"], problems(data))
    end

    it "refuses a read finding that does not say where" do
      data["findings"][1]["where"] = " "

      assert_equal(["findings 2: where is empty"], problems(data))
    end

    it "refuses a count with no data date" do
      data["findings"][3].delete("data_as_of")

      assert_equal(["findings 4: a count needs data_as_of, the date of the data"], problems(data))
    end

    it "refuses a file that does not name the date of its data" do
      data["data_as_of"] = ""

      assert_equal(["data_as_of: the section is missing"], problems(data))
    end

    it "refuses a supporting work table with seven rows, and names the missing row" do
      data["supporting_work"].pop

      assert_equal(["supporting_work: 7 rows, needs all 8 in order. Missing: settings_or_keys"], problems(data))
    end

    it "refuses a supporting work row with no answer" do
      data["supporting_work"][2]["answer"] = nil

      assert_equal(["supporting_work database_change: answer must be one of yes, no; got nil"], problems(data))
    end

    it "refuses a flags table with a row left out" do
      data["flags"].delete_at(0)

      assert_equal(["flags: 4 rows, needs all 5 in order. Missing: money"], problems(data))
    end

    it "refuses a check with a colour it does not know" do
      data["checks"][0]["color"] = "blue"

      assert_equal(["checks understand: color must be one of green, yellow, red; got \"blue\""], problems(data))
    end

    it "refuses a kind of request it does not know" do
      data["kind"] = "improves"

      assert_equal(["kind: must be one of adds, changes, removes, fixes; got \"improves\""], problems(data))
    end

    it "refuses an estimate that is not a Fibonacci number" do
      data["estimate"]["points"] = 4

      assert_equal(["estimate: points must be one of 1, 2, 3, 5, 8, 13, 21; got 4"], problems(data))
    end

    describe "with an epic, which lists its pieces of work" do
      let(:epic) do
        data.merge(
          "pieces" => [
            { "name" => "Send at submit", "app" => "Direct", "points" => 5, "text" => "Made up." },
            { "name" => "Check the rules", "app" => "Lending", "points" => 8, "text" => "Made up." },
          ],
          "effort" => { "option" => "B" },
          "estimate" => { "argument" => "Made up." },
        )
      end

      it "is valid with points on each piece and none on the estimate" do
        assert_equal([], problems(epic))
      end

      it "adds up the points of the pieces" do
        assert_equal(13, Assess::Assessment.new(epic).points)
      end

      it "refuses a single number beside the pieces, because two totals can disagree" do
        epic["estimate"]["points"] = 13

        assert_equal(["estimate: remove points. The page adds up the pieces"], problems(epic))
      end

      it "refuses a piece whose points are not a Fibonacci number" do
        epic["pieces"][1]["points"] = 4

        assert_equal(["pieces 2: points must be one of 1, 2, 3, 5, 8, 13, 21; got 4"], problems(epic))
      end

      it "refuses an empty list of pieces" do
        epic["pieces"] = []

        assert_equal(["pieces: an epic needs at least one piece of work"], problems(epic))
      end
    end

    it "refuses a blind spot with no grade" do
      data["blind_spots"][0].delete("grade")

      assert_equal(["blind_spots 1: grade must be one of high, medium, low; got nil"], problems(data))
    end

    it "refuses a blind spot that does not say what happens if we ignore it" do
      data["blind_spots"][2]["if_ignored"] = ""

      assert_equal(["blind_spots 3: if_ignored is empty"], problems(data))
    end

    # A choice whose options cost the same is a detail for the plan, not a decision for the owner.
    it "refuses a Decide question that does not say how its options differ" do
      data["questions_for_owner"][2].delete("differs_by")

      assert_equal(["questions_for_owner 3: differs_by must be one of cost, risk; got nil. " \
                    "A choice with the same cost and risk is a detail for the plan"], problems(data))
    end

    it "refuses a recommendation with no case against it" do
      data["recommendation"].delete("against")

      assert_equal(["recommendation: against is empty"], problems(data))
    end
  end

  describe "a file that cannot be assessed" do
    let(:short) do
      data.slice("ticket", "data_as_of", "summary", "plain_words", "questions_for_others")
          .merge("top_line" => "cannot_assess")
    end

    it "is valid with no options, estimate or recommendation" do
      assert_equal([], problems(short))
    end

    it "is refused with an estimate" do
      short["estimate"] = data["estimate"]

      assert_equal(["estimate: remove it. cannot_assess has no options, estimate or recommendation"], problems(short))
    end

    it "is refused with options and a recommendation, and names both" do
      short.merge!(data.slice("options", "recommendation"))

      assert_equal([
        "options: remove it. cannot_assess has no options, estimate or recommendation",
        "recommendation: remove it. cannot_assess has no options, estimate or recommendation",
      ], problems(short))
    end

    it "is refused with no question for a named person" do
      short["questions_for_others"] = []

      assert_equal(["questions_for_others: cannot_assess needs one question for one named person"], problems(short))
    end
  end

  describe "#validate!" do
    it "returns the assessment when the data is complete" do
      assessment = Assess::Assessment.new(data)

      assert_same(assessment, assessment.validate!)
    end

    it "raises with every problem in one message" do
      data.delete("flags")
      data["top_line"] = "maybe"

      error = assert_raises(Assess::Assessment::Invalid) { Assess::Assessment.new(data).validate! }
      assert_match(/top_line: must be one of ready, not_ready, cannot_assess; got "maybe"\nflags: the section is missing/, error.message)
    end
  end

  describe ".load" do
    it "says so when the file is not JSON" do
      path = File.join(Dir.mktmpdir("assessment-test"), "assessment.json")
      File.write(path, "{ not json")

      error = assert_raises(Assess::Assessment::Invalid) { Assess::Assessment.load(path) }
      assert_match(/assessment.json is not valid JSON/, error.message)
    end
  end
end
