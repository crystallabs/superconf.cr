require "./spec_helper"

# Counts calls from a block that captures nothing (see the off_change spec).
module ReviewSpec
  class_property calls = 0
end

describe Superconf do
  it "answers at_default? alike through an alias, for a nil default and an empty value" do
    o = Superconf.register "rv1.s", nil.as(String?), parse: Superconf::ENV_STRING
    a = Superconf.register_alias "rv1.alt", "rv1.s"
    a.at_default?.should be_true
    o.set ""
    o.at_default?.should be_false
    a.at_default?.should be_false
  end

  it "unregisters one block per off_change, even among equal ones" do
    o = Superconf.register "rv2.n", 0
    # Captures nothing, so both registrations hold an equal Proc.
    handles = Array.new(2) { o.on_change { ReviewSpec.calls += 1 } }
    o.off_change(handles[0]).should be_true
    o.set 1
    ReviewSpec.calls.should eq 1
    o.off_change(handles[1]).should be_true
    o.off_change(handles[1]).should be_false
    o.set 2
    ReviewSpec.calls.should eq 1
  end

  it "records a new default before on_change blocks run" do
    o = Superconf.register "rv3.n", 1
    seen = [] of {Int32, Int32, Bool}
    o.on_change { seen << {o.value, o.default, o.at_default?} }
    Superconf.set_default "rv3.n", 2
    seen.should eq [{2, 2, true}]
  end

  it "leaves argv as typed when a flag's value is bad" do
    Superconf.register "rv4.on", false
    argv = ["--rv4-on=maybe", "file", "--dump-config", "--", "--rv4-on"]
    typed = argv.dup
    expect_raises(Superconf::Error, /cannot parse "maybe"/) do
      Superconf.load_args argv, defer_dump: true
    end
    argv.should eq typed
    argv = ["--rv4-on=yes", "file", "--", "--rv4-on"]
    Superconf.load_args argv
    argv.should eq ["file", "--", "--rv4-on"]
  ensure
    Superconf.pending_dump = nil
  end

  it "dumps a nil value to the env format as unset, not as an empty string" do
    o = Superconf.register "rv5.s", nil.as(String?), parse: Superconf::ENV_STRING
    env = -> { String.build { |s| Superconf.dump(s, Superconf::Format::Env) { |opt| opt.key == "rv5.s" } } }
    env.call.should eq "unset RV5_S\n"
    o.set ""
    env.call.should eq "export RV5_S=''\n"
  end

  it "takes digit grouping in floats and durations, as in integers" do
    f = Superconf.register "rv6.f", 1.0
    t = Superconf.register "rv6.t", 1.second
    Superconf.load_yaml "rv6: {f: 1_000.5, t: 1_500ms}", "spec"
    f.value.should eq 1000.5
    t.value.should eq 1.5.seconds
    expect_raises(Superconf::Error) { f.set_from_string "_1", Superconf::Source::Runtime, "r" }
  end

  it "loads a .json file with surrogate-pair escapes" do
    s = Superconf.register "rv7.s", ""
    path = File.tempname("superconf-review", ".json")
    File.write path, %q({"rv7": {"s": "\ud83d\uDE00 \u00e9 \\ud83d\\ude00"}})
    Superconf.load_file path
    s.value.should eq %q(😀 é \ud83d\ude00)
  ensure
    File.delete path if path
  end

  it "keeps a value with control characters on its row of the pretty dump" do
    Superconf.register "rv8.s", ""
    ENV["RV8_S"] = "a\nb\e[1m"
    Superconf.load_env
    out = String.build { |s| Superconf.dump(s, Superconf::Format::Pretty) { |o| o.key == "rv8.s" } }
    out.lines.size.should eq 3
    out.lines.last.should eq %q(rv8.s   a\nb\e[1m  env RV8_S="a\nb\e[1m")
  ensure
    ENV.delete "RV8_S"
  end

  it "does not call a block that an earlier one unregistered" do
    o = Superconf.register "rv9.n", 0
    seen = [] of String
    second = Proc(Nil).new { }
    o.on_change do
      seen << "first"
      o.off_change second
    end
    second = o.on_change { seen << "second" }
    o.on_change { seen << "third" }
    o.set 1
    seen.should eq ["first", "third"]
  end

  it "raises Error for a value that is not valid UTF-8, which only the env format holds" do
    Superconf.register "rv10.s", "a\xffb"
    # JSON first: an unguarded YAML dump aborts the whole spec run.
    {Superconf::Format::Json, Superconf::Format::Report, Superconf::Format::Yaml}.each do |format|
      io = IO::Memory.new
      expect_raises(Superconf::Error, /cannot dump option "rv10.s"/) do
        Superconf.dump(io, format) { |o| o.key == "rv10.s" }
      end
      io.size.should eq 0
    end
    env = String.build { |s| Superconf.dump(s, Superconf::Format::Env) { |o| o.key == "rv10.s" } }
    env.should eq "export RV10_S='a\xffb'\n"
  ensure
    Superconf.set "rv10.s", "" # the registry is shared: leave it dumpable
  end
end
