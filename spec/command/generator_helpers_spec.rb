# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

describe Command::GeneratorHelpers do
  let(:helper) do
    Class.new do
      include Command::GeneratorHelpers

      public :substitute_template_variables
    end.new
  end

  # Issue #515: minimal containers and cron jobs run without a UTF-8 locale.
  it "substitutes a non-ASCII value into a template containing non-ASCII characters without a UTF-8 locale" do
    Dir.mktmpdir("cpflow-generator-helpers") do |directory|
      path = File.join(directory, "template.yml")
      File.write(path, "# Café ✓\nbranch: __BRANCH__\n", encoding: "UTF-8")

      with_external_encoding(Encoding::US_ASCII) do
        helper.substitute_template_variables(path, "__BRANCH__" => "développement")
      end

      expect(File.read(path, encoding: "UTF-8")).to eq("# Café ✓\nbranch: développement\n")
    end
  end
end
