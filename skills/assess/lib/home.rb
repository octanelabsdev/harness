# frozen_string_literal: true

require "yaml"

# Where the skill lives, and where one person keeps their assessments.
#
# The skill folder holds code and the template, and nothing a person edits. The home folder holds
# what belongs to that person: settings.yml, one folder for each ticket, and the records below each one.
# ASSESS_HOME names another home folder. The specs set it, so that they never open the real one.
module Assess
  ROOT = File.expand_path("..", __dir__)

  module Home
    DEFAULT = "~/assessments"
    VARIABLE = "ASSESS_HOME"
    SETTINGS = "settings.yml"

    module_function

    def dir(env = ENV)
      chosen = env[VARIABLE].to_s.strip
      File.expand_path(chosen.empty? ? DEFAULT : chosen)
    end

    # An empty hash when the file is not there yet: the scripts need only the project name from it.
    def settings(env = ENV)
      path = File.join(dir(env), SETTINGS)
      File.file?(path) ? (YAML.safe_load_file(path) || {}) : {}
    end

    def project(env = ENV)
      name = settings(env)["project"].to_s.strip
      name.empty? ? "default" : name
    end
  end
end
