require "./spec_helper"

describe Superconf do
  it "answers at_default? alike through an alias, for a nil default and an empty value" do
    o = Superconf.register "rv1.s", nil.as(String?), parse: Superconf::ENV_STRING
    a = Superconf.register_alias "rv1.alt", "rv1.s"
    a.at_default?.should be_true
    o.set ""
    o.at_default?.should be_false
    a.at_default?.should be_false
  end
end
