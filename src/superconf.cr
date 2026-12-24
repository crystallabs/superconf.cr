require "option_parser"
require "./superconf/option"

# See `Superconf::Option` for the high-level overview. This file holds the
# process-wide singleton registry and its load/dump machinery.
#
# Framework-agnostic: a terminal library and the app using it can both register
# into the same registry, so every option appears in one combined, dumpable list.
module Superconf
  @@options = {} of String => AbstractOption
  # The key of the option that claimed each CLI flag, each explicit `env:`
  # name and each derived env suffix: what the collision guards of
  # `register`/`register_alias` look up, so that a registration costs the
  # same however many options came before it.
  @@cli_owner = {} of String => String
  @@env_owner = {} of String => String
  @@derived_env_owner = {} of String => String
  @@env_prefix = ""
  @@app_name = "app"

  # Prefix prepended to *derived* environment-variable names (options that did
  # not pass an explicit `env:`). The final application typically sets this once
  # to brand the whole config space, e.g. `Superconf.env_prefix = "CRYSTERM_"`.
  # It is applied lazily, so it affects options registered before it is set too.
  class_property env_prefix : String

  # Application name used by `default_config_path` (e.g. `~/.config/<name>/...`).
  class_property app_name : String

  @@on_unknown_key : Proc(String, String, Nil)? = nil

  # Registers the block called for each config-file entry that names no
  # registered option, with the entry's key and the document's origin. Without
  # one such entries are ignored: a file may be shared with another program,
  # or be older than the options it is read with. A program that knows better
  # can warn, or be strict and raise, which ends the load at that entry, the
  # ones before it applied:
  #
  # ```
  # Superconf.on_unknown_key do |key, origin|
  #   raise Superconf::Error.new("unknown config option #{key.inspect} (#{origin})")
  # end
  # ```
  #
  # An unknown group is one entry, reported under its own name, not once per
  # key in it. There is one block: another call replaces it. Set it before
  # `configure!`/`load_*`, once every option is registered.
  def self.on_unknown_key(&block : String, String ->) : Nil
    @@on_unknown_key = block
  end

  # Drops the `on_unknown_key` block: unknown entries are ignored again.
  def self.ignore_unknown_keys : Nil
    @@on_unknown_key = nil
  end

  # Look up an option, or `nil`.
  def self.[]?(key : String) : AbstractOption?
    @@options[key]?
  end

  # Look up an option, raising `Superconf::Error` if it isn't registered.
  def self.[](key : String) : AbstractOption
    @@options[key]? || raise Error.new("unknown config option: #{key.inspect}")
  end

  def self.registered?(key : String) : Bool
    @@options.has_key? key
  end

  # Whether some source — a config file, an env var, a flag, a runtime
  # assignment — set option *key*, whatever value it chose: answered by the
  # option's `source`, not by its value, so a user who pins an option to the
  # value that happens to be its default is still heard ("should the
  # configured value override a programmatic one" — yes, they asked for it).
  # A `set_default` leaves the option unconfigured; a `reset` makes it so
  # again. The value-based question is `AbstractOption#at_default?`.
  def self.configured?(key : String) : Bool
    !self[key].source.default?
  end

  # Parser for a `String?`-valued option: the built-in casts cover `String`
  # but not the `String | Nil` union, so such options pass this proc
  # explicitly. A present value is taken verbatim.
  ENV_STRING = ->(s : String) { s.as(String?) }

  # Guard `register`/`register_alias` against re-using a key.
  private def self.ensure_unregistered(key : String) : Nil
    raise ArgumentError.new("Config option already registered: #{key.inspect}") if @@options.has_key?(key)
  end

  # The CLI flags `load_args` always registers itself. An option that claimed
  # one of these would have its handler overwritten by the built-in (handlers
  # are keyed by flag string), so it must be rejected up front — see
  # `ensure_cli_free`.
  RESERVED_CLIS = {"--config", "--dump-config"}

  # Raise the collision guards' `ArgumentError` when *owner*, the key of an
  # option that already claimed the surface *label* names, is set.
  private def self.reject_clash(label : String, owner : String?) : Nil
    raise ArgumentError.new("#{label} already used by config option #{owner.inspect}") if owner
  end

  # Guard `register`/`register_alias` against a key that cannot be written
  # back: an empty key, or one with an empty dotted segment (`.a`, `a..b`,
  # `a.`), nests under an empty mapping key in the grouped dumps, which a
  # reload cannot tell from the top level.
  private def self.ensure_key_valid(key : String) : Nil
    if key.empty? || key.starts_with?('.') || key.ends_with?('.') || key.includes?("..")
      raise ArgumentError.new("invalid config option key #{key.inspect}: empty, or with an empty dotted segment")
    end
  end

  # Guard `register`/`register_alias` against two options claiming the same CLI
  # flag. Distinct keys can still derive (or be given) the same `cli` — e.g.
  # `log.level` and `log_level` both yield `--log-level`, since `derive_cli`
  # maps both `.` and `_` to `-` — and `load_args` keys its `OptionParser`
  # handlers by flag string, so the second registration would silently overwrite
  # the first, leaving one option unreachable from the command line. Also rejects
  # the built-in flags `--config`/`--dump-config` for the same reason.
  private def self.ensure_cli_free(cli : String) : Nil
    if RESERVED_CLIS.includes?(cli)
      raise ArgumentError.new("CLI flag #{cli.inspect} is reserved by Superconf and cannot be used by a config option")
    end
    reject_clash "CLI flag #{cli.inspect}", @@cli_owner[cli]?
  end

  # Guard `register`/`register_alias` against two options claiming the same
  # *explicit* `env:` name. Two options sharing one environment variable can't be
  # set independently — `load_env` reads the single variable into both, and
  # `dump_env` emits two `export FOO=…` lines, breaking the dump→reload
  # round-trip.
  #
  # Only *explicit* names are checked here; a *derived* clash is caught
  # separately by `ensure_derived_env_free`. An explicit-vs-derived clash depends
  # on `env_prefix` (set lazily, possibly after registration) and can't be
  # detected reliably, so it's not checked.
  private def self.ensure_env_free(env : String?) : Nil
    return unless env
    reject_clash "environment variable #{env.inspect}", @@env_owner[env]?
  end

  # Guard two *derived* env names from colliding. Not implied by a CLI clash:
  # `env_name` upper-cases the key while `derive_cli` preserves case, so two keys
  # differing only in letter case — e.g. `case.foo` vs `casE.foo` — derive the
  # *same* env var (`CASE_FOO`) but *different* CLI flags. Left unguarded,
  # `load_env`/`dump_env` would collapse both options to one value on a
  # dump→reload round-trip, the same breakage `ensure_env_free` prevents for
  # explicit names. The check is prefix-independent (both share the lazy
  # `env_prefix`). Only options that *derive* their env are compared; an
  # explicit name sidesteps the collision (the documented escape hatch).
  private def self.ensure_derived_env_free(key : String) : Nil
    suffix = derived_env_suffix(key)
    if owner = @@derived_env_owner[suffix]?
      reject_clash "environment variable #{(@@env_prefix + suffix).inspect} (derived from key #{key.inspect})", owner
    end
  end

  # Enter a freshly built option into the registry and record the surfaces
  # it claims for the collision guards.
  private def self.add(opt : AbstractOption) : Nil
    @@options[opt.key] = opt
    @@cli_owner[opt.cli] = opt.key
    if env = opt.explicit_env
      @@env_owner[env] = opt.key
    else
      @@derived_env_owner[derived_env_suffix(opt.key)] = opt.key
    end
  end

  # The suffix `env_name` derives from a key (before the lazy `env_prefix`): the
  # key upper-cased with `.` and `-` folded to `_`.
  private def self.derived_env_suffix(key : String) : String
    key.tr(".-", "__").upcase
  end

  # The environment-variable name for *opt*: its explicit `env:` if given, else
  # `env_prefix` + the derived suffix. Computed lazily so a prefix set after
  # registration still applies.
  def self.env_name(opt : AbstractOption) : String
    opt.explicit_env || (@@env_prefix + derived_env_suffix(opt.key))
  end

  # Resolve the CLI flag and (optional) explicit env name for a freshly
  # registered option or alias keyed *key*, and run the collision guards. Shared
  # by `register` and `register_alias` so the derive-then-guard sequence lives in
  # one place. Returns the resolved `{cli, env}`.
  #
  # An *empty* explicit override is treated as no override (derive instead),
  # same as `nil`. A blank `env:`/`cli:` would otherwise yield an unusable
  # surface (`ENV[""]` never set; a valueless `OptionParser.on("=VALUE")` flag),
  # breaking the env dump's round-trip. Folding "" into the derived name matches
  # the library's "present-but-empty means unset" philosophy.
  private def self.derive_surfaces(key : String, cli : String?, env : String?) : {String, String?}
    the_cli = cli.presence || derive_cli(key)
    the_env = env.presence
    ensure_cli_free the_cli
    ensure_env_free the_env
    ensure_derived_env_free key if the_env.nil?
    {the_cli, the_env}
  end

  # Register a new option and return a typed handle whose `#value` you can read
  # directly. The value type `T` is inferred from *default*.
  #
  # *cli* and *group* are derived from *key* unless given; *env* defaults to a
  # lazily-derived name (see `env_name`). For value types beyond the built-ins
  # (`Bool`, the primitive `Int`/`Float` types, `String`, `Char`, `Time::Span`,
  # `Enum`) pass a *parse* proc. *validate* is an optional predicate run against every effective value
  # (and against *default*); a false result raises `Superconf::Error`.
  #
  # Registering a key that already exists raises — keys are unique.
  def self.register(key : String, default : T, *,
                    env : String? = nil, cli : String? = nil,
                    group : String? = nil, description : String = "",
                    parse : Proc(String, T)? = nil,
                    validate : Proc(T, Bool)? = nil) : Option(T) forall T
    ensure_key_valid key
    ensure_unregistered key
    the_cli, the_env = derive_surfaces(key, cli, env)
    opt = Option(T).new(
      key,
      default,
      explicit_env: the_env,
      cli: the_cli,
      group: group || derive_group(key),
      description: description,
      parse: parse,
      validate: validate,
    )
    add opt
    opt
  end

  # Declare a *typed* option: registers it (so it gets an env var, CLI flag,
  # config key, source tracking, and a line in every dump) **and** defines
  # statically-typed accessors `Superconf.<name>` / `Superconf.<name>=`, where
  # `<name>` is the key with dots and dashes turned into underscores.
  #
  # Ergonomic front door — `Superconf.screen_resize_interval` returns the value
  # directly, with no string key or type argument, reading a cached handle (no
  # hash lookup). Libraries and apps use it by reopening the module:
  #
  # ```
  # module Superconf
  #   option "myapp.refresh", 1.second, description: "Refresh interval"
  # end
  #
  # Superconf.myapp_refresh # => Time::Span (typed)
  # Superconf.myapp_refresh = 5.seconds
  # ```
  #
  # Accepts the same options as `register`, including `parse:` and `validate:`.
  macro option(key, default, *, description = "", env = nil, cli = nil, group = nil, parse = nil, validate = nil)
    {% name = key.tr(".-", "__") %}
    {% const = ("OPT_" + name).id %}
    # An option keyed `app_name`, `reset` or `dump` would replace the
    # registry's own method, or half of a property (the typed `app_name=`
    # setter would still win over the macro's reader): a compile-time error
    # rather than a surprise at run time.
    {% if @type.class.has_method?(name) || @type.class.has_method?(name + "=") %}
      {% raise "option key #{key.id} would define Superconf.#{name.id}, which the registry already has: use register, or another key" %}
    {% end %}
    {% name = name.id %}
    # Stored in a constant: infers its type from the generic `register` return,
    # so no type annotation is needed.
    {{ const }} = register({{ key }}, {{ default }}, env: {{ env }}, cli: {{ cli }}, group: {{ group }}, description: {{ description }}, parse: {{ parse }}, validate: {{ validate }})

    # Constants initialize lazily, only when first referenced. This bare
    # reference (a module-body statement, which *is* eager) forces registration
    # at load time, so the option is registered even if its accessor is never
    # referenced from code the program runs. See the "registers eagerly
    # regardless of use" spec.
    {{ const }}

    # Typed reader.
    def self.{{ name }}
      {{ const }}.value
    end

    # Typed writer at `Source::Runtime`.
    def self.{{ name }}=(value)
      {{ const }}.set value
    end
  end

  # Dynamic, string-keyed read. Prefer the typed accessor (`Superconf.<name>`)
  # in normal code; this is for keys known only at runtime. Raises if the key
  # is unknown or *type* doesn't match how the option was registered.
  def self.get(key : String, type : T.class) : T forall T
    typed(key, type).value
  end

  # Dynamic, string-keyed write at `Source::Runtime` (always wins). Raises on
  # type mismatch. Prefer `Superconf.<name> = ...` in normal code.
  def self.set(key : String, value : T, source : Source = Source::Runtime, origin : String = "API") : Nil forall T
    opt = resolve self[key]
    opt.try_set(value, source, origin) || raise type_mismatch(key, opt, T)
  end

  # Puts option *key* back to its registered default, at `Source::Default`
  # precedence, as if no file, variable, flag or assignment had ever set it —
  # so the next load from any source applies again. For an alias, the shared
  # value is reset. Raises on an unknown key.
  def self.reset(key : String) : Nil
    self[key].reset
  end

  # Registers *block* to run whenever option *key*'s value changes (see
  # `AbstractOption#on_change`); returns the handle `off_change` takes.
  def self.on_change(key : String, &block : ->) : Proc(Nil)
    self[key].on_change(&block)
  end

  # Unregisters a *block* `on_change` returned for option *key*.
  def self.off_change(key : String, block : Proc(Nil)) : Bool
    self[key].off_change block
  end

  # Change the *default* of an already-registered option. Unlike `set` (which
  # writes at `Source::Runtime` and wins over everything), this writes at
  # `Source::Default` precedence, so a config file / env var / CLI flag / runtime
  # assignment still overrides it. Use it when an app wants a different baseline
  # than a library's registered default — e.g. crysterm choosing a different
  # `tput.read_timeout` — while keeping it user-overridable.
  #
  # Also updates the recorded default (so dumps and `default_string` stay
  # consistent). If a higher-precedence source already set the value, the
  # effective value is left untouched; only the recorded default changes. Call
  # it early (before `configure!`/`load_*`).
  def self.set_default(key : String, value : T) : Nil forall T
    opt = resolve self[key]
    opt.try_set_default(value) || raise type_mismatch(key, opt, T)
  end

  # Register an *alias*: a second name (*alias_key*) for an already-registered
  # option (*target_key*). The alias shares the target's value, type, default,
  # parsing and validation, and gets its own config key, env var and CLI flag
  # (derived from *alias_key* unless overridden). Reading or writing either name
  # affects the one shared value.
  #
  # Use it, like `set_default`, when an app wants to *promote* a library's option
  # under its own name. The library's name keeps working; the app's name becomes
  # an equal surface beside it:
  #
  # ```
  # module Superconf
  #   option "screen.resize_interval", 0.2.seconds # declared by a library
  # end
  #
  # Superconf.register_alias "myapp.refresh", "screen.resize_interval"
  # Superconf.set "myapp.refresh", 1.second             # writes the shared value
  # Superconf.get("screen.resize_interval", Time::Span) # => 1.second
  # # MYAPP_REFRESH / --myapp-refresh / `myapp.refresh:` now work too
  # ```
  #
  # Aliasing an alias is allowed and resolves to the same underlying option.
  # Registering an *alias_key* that already exists raises; an unknown
  # *target_key* raises. Call it early (before `configure!`/`load_*`). Returns
  # the alias handle.
  def self.register_alias(alias_key : String, target_key : String, *,
                          env : String? = nil, cli : String? = nil,
                          group : String? = nil, description : String? = nil) : AbstractOption
    ensure_key_valid alias_key
    ensure_unregistered alias_key
    root = resolve self[target_key]
    the_cli, the_env = derive_surfaces(alias_key, cli, env)
    a = root.build_alias(
      alias_key,
      explicit_env: the_env,
      cli: the_cli,
      group: group || derive_group(alias_key),
      description: description || root.description,
    )
    add a
    a
  end

  # Declare a *typed alias* of *target*: registers an alias named *key* (see
  # `register_alias`) and defines the typed accessors `Superconf.<name>` /
  # `Superconf.<name>=` of value type *type*, where `<name>` is *key* with dots
  # and dashes turned into underscores. The alias counterpart of `option` — the ergonomic,
  # typed way for an app to promote a lower-level option:
  #
  # ```
  # module Superconf
  #   option_alias "myapp.refresh", "screen.resize_interval", Time::Span
  # end
  #
  # Superconf.myapp_refresh = 1.second # writes the shared value
  # Superconf.myapp_refresh            # => Time::Span
  # ```
  #
  # *type* is the target option's value type. The target must already be
  # registered when this runs (declare the library's `option` first).
  macro option_alias(key, target, type, *, description = nil, env = nil, cli = nil, group = nil)
    {% name = key.tr(".-", "__") %}
    {% const = ("OPT_" + name).id %}
    # An option keyed `app_name`, `reset` or `dump` would replace the
    # registry's own method, or half of a property (the typed `app_name=`
    # setter would still win over the macro's reader): a compile-time error
    # rather than a surprise at run time.
    {% if @type.class.has_method?(name) || @type.class.has_method?(name + "=") %}
      {% raise "option key #{key.id} would define Superconf.#{name.id}, which the registry already has: use register, or another key" %}
    {% end %}
    {% name = name.id %}
    # Typed here, once: a *type* that is not the target's is a
    # `Superconf::Error` as the program loads, not a cast failure on the
    # first read.
    {{ const }} = register_alias({{ key }}, {{ target }}, env: {{ env }}, cli: {{ cli }}, group: {{ group }}, description: {{ description }}).as?(Alias({{ type }})) ||
      raise Error.new("option_alias #{ {{ key }}.inspect}: target #{ {{ target }}.inspect} is not of type {{ type }}")
    # Force eager registration (see the `option` macro for why).
    {{ const }}

    # Typed reader of the shared value. Reads the cached alias handle directly
    # (no hash lookup).
    def self.{{ name }} : {{ type }}
      {{ const }}.value
    end

    # Typed writer at `Source::Runtime` of the shared value.
    def self.{{ name }}=(value : {{ type }})
      {{ const }}.set(value)
    end
  end

  # The typed option, or a clear error on unknown key / type mismatch. Resolves
  # aliases to the underlying option, so `get`/`set` work through either name.
  private def self.typed(key : String, type : T.class) : Option(T) forall T
    opt = resolve self[key]
    opt.as?(Option(T)) || raise type_mismatch(key, opt, T)
  end

  private def self.type_mismatch(key : String, opt : AbstractOption, type : T.class) : Error forall T
    Error.new("config option #{key.inspect} is #{opt.class}, not Option(#{T})")
  end

  # Follow an alias chain to the underlying (non-alias) option.
  private def self.resolve(opt : AbstractOption) : AbstractOption
    while t = opt.alias_target
      opt = t
    end
    opt
  end

  # Does *opt* carry a `String` (or `String?`, see `ENV_STRING`) value,
  # directly or through an alias? An empty value is legitimate only for such
  # an option; parsing "" into any other type raises, so `apply_string`
  # treats the two cases differently.
  private def self.string_valued?(opt : AbstractOption) : Bool
    root = resolve(opt)
    root.is_a?(Option(String)) || root.is_a?(Option(String?))
  end

  # Sets *opt* from *str*, as every loader does: a *present but empty* value
  # is taken as unset for a typed, non-String option — an empty env var
  # (`MYAPP_THREADS=`), an empty flag value (`--threads=`), an empty scalar
  # (`threads: ""`, say a templated config whose variable expanded to
  # nothing) are the shell-conventional "not really set", commonly
  # unintentional, and parsing "" into Int/Float/Bool/Char/Time::Span/Enum
  # raises, which would abort the whole `configure!`. A String option still
  # takes "" as a real value, so `MYAPP_TITLE=` clears the title instead of
  # being silently dropped.
  private def self.apply_string(opt : AbstractOption, str : String, source : Source, origin : String) : Nil
    return if str.empty? && !string_valued?(opt)
    opt.set_from_string str, source, origin
  end

  # Iterate every option, ordered by key.
  def self.each(& : AbstractOption ->) : Nil
    sorted.each { |o| yield o }
  end

  private def self.derive_cli(key : String) : String
    "--" + key.tr("._", "--")
  end

  private def self.derive_group(key : String) : String
    key.includes?('.') ? key.split('.', 2)[0] : "general"
  end

  # ---- loaders ---------------------------------------------------------

  # Apply matching environment variables (at `Source::Env`). No-op for any
  # option whose env var is unset. Returns `self` for chaining.
  def self.load_env
    @@options.each_value do |opt|
      name = env_name(opt)
      if v = ENV[name]?
        apply_string opt, v, Source::Env, %(env #{name}="#{v}")
      end
    end
    self
  end

  # Apply command-line options (at `Source::CommandLine`). Recognized flags are
  # matched against the registry; two built-ins are always available:
  #
  # * `--config FILE`        — additionally load a YAML/JSON config file
  # * `--dump-config [FMT]`  — dump configuration (yaml|json|env|pretty|report,
  #   default yaml) and exit; the next word is FMT only when it names a
  #   format (`dump_format?`), so `--dump-config notes.md` dumps YAML and
  #   leaves `notes.md` to the application
  #
  # Unknown options are ignored so an app's own parsing is left intact. By
  # default the real *argv* is consumed (recognized flags removed); pass
  # `consume: false` to leave it as it is. A bad value raises `Error`, with
  # *argv* untouched. Returns `self`.
  #
  # With `defer_dump: true`, a `--dump-config` is noted in `pending_dump`
  # instead of dumping and exiting on the spot: for a library that reads the
  # arguments as soon as it loads, before the application has registered its
  # own options, which would otherwise be missing from the dump. The
  # application (or the library, at a later point of its own) then calls
  # `dump_pending` once every option is registered.
  def self.load_args(argv : Array(String) = ARGV, *, consume : Bool = true, defer_dump : Bool = false)
    # A copy: `parse_args` respells some flags, which must not show in *argv*
    # when a bad value raises.
    target = argv.dup
    # Everything from a `--` on is the application's, the `--` included:
    # `OptionParser` would drop the separator, and the application's own
    # parser then take the operands after it for flags. Set aside here, put
    # back once the rest is parsed.
    operands = (i = target.index("--")) ? target.pop(target.size - i) : nil
    parse_args target, defer_dump
    if consume
      target.concat operands if operands
      argv.replace target
    end
    self
  end

  # Marks the flag `prepare_args` rewrites a bool's `--flag=VALUE` to: a
  # control character no flag typed on a command line carries.
  private BOOL_VALUE_MARK = "\u0001"

  # `load_args` over the part of the command line before any `--`.
  private def self.parse_args(target : Array(String), defer_dump : Bool) : Nil
    prepare_args target
    parser = OptionParser.new
    # Flags OptionParser reported as given without their required value. The
    # `missing_option` handler below is a no-op, but OptionParser still calls the
    # value handler afterwards with an empty string, which would raise for a
    # typed (non-String) option — record offending flags here and skip them.
    missing = Set(String).new
    @@options.each_value do |opt|
      if opt.bool?
        parser.on(opt.cli, opt.description) do
          opt.set_from_string("true", Source::CommandLine, "command line (#{opt.cli})")
        end
        # Only add a `--no-` negation for a long flag. A short or custom flag
        # with no leading `--` (e.g. `-d`) leaves the string unchanged, so
        # registering it again would overwrite the positive handler (handlers
        # are keyed by flag) and make the flag set `false`, with no way to turn
        # the option on.
        no = opt.cli.sub("--", "--no-")
        # Also suppress it when the negation collides with another option's
        # *primary* flag — e.g. `option "color", true` derives `--no-color`,
        # the same flag a `no_color` option derives (the real NO_COLOR
        # convention). Since handlers are keyed by flag, registering the
        # negation would clobber the explicit option's handler non-
        # deterministically. An explicit flag always wins over a derived
        # negation.
        if no != opt.cli && !@@cli_owner.has_key?(no)
          parser.on(no, "Disable #{opt.key}") do
            opt.set_from_string("false", Source::CommandLine, "command line (#{no})")
          end
        end
        # `--flag=VALUE`, as every other option type takes it (see
        # `prepare_args`); for a long flag only, as the negation is — a
        # short flag's handler is keyed by its one letter.
        if opt.cli.starts_with?("--")
          parser.on("#{opt.cli}#{BOOL_VALUE_MARK}=VALUE", "") do |v|
            apply_string opt, v, Source::CommandLine, "command line (#{opt.cli}=#{v})"
          end
        end
      else
        parser.on("#{opt.cli}=VALUE", opt.description) do |v|
          # A *missing* value — a trailing `--flag` with nothing after it,
          # recorded in `missing` by `missing_option` — is skipped for every
          # option; an *explicit* empty assignment, `--flag=`, is present but
          # empty, so `missing_option` never fires, and `apply_string` takes
          # it as unset for a typed option and as "" for a String one.
          next if v.empty? && missing.includes?(opt.cli)
          apply_string opt, v, Source::CommandLine, "command line (#{opt.cli})"
        end
      end
    end
    parser.on("--config=FILE", "Load configuration from FILE (YAML or JSON)") do |f|
      next if f.empty? # `--config` with no path: nothing to load (see `missing`)
      load_file f
    end
    # The format a `--dump-config` asked for. Only noted here: the dump runs
    # once the whole of *argv* is parsed, so the flags after it on the command
    # line, and a `--config FILE` given anywhere, are in it.
    requested = nil.as(Format?)
    parser.on("--dump-config [FORMAT]", "Dump configuration (yaml|json|env|pretty|report) and exit") do |fmt|
      requested = parse_format(fmt)
    end
    parser.invalid_option { } # leave unknown flags for the app
    parser.missing_option { |flag| missing << flag }
    parser.parse target
    if format = requested
      if defer_dump
        @@pending_dump = format
      else
        dump STDOUT, format
        exit
      end
    end
  end

  # Respells two forms in *argv* that `OptionParser` reads differently from
  # what they mean, before it parses them:
  #
  # * a bare `--dump-config` becomes `--dump-config=yaml` where the word
  #   after it names no format (`dump_format?`): `OptionParser` takes that
  #   word as the flag's optional FORMAT whatever it is, so the flag is made
  #   to stand alone and the word stays for the application;
  # * a bool option's `--flag=VALUE` — to `OptionParser` an unknown flag,
  #   since `--flag` takes no value — is marked (`BOOL_VALUE_MARK`) as the
  #   value-taking flag `parse_args` registers beside it.
  #
  # A word that is the *value* of the flag before it (`--title
  # --dump-config`) is left as typed.
  private def self.prepare_args(argv : Array(String)) : Nil
    takes_value = Set{"--config"}
    bools = Set(String).new
    @@options.each_value do |o|
      if !o.bool?
        takes_value << o.cli
      elsif o.cli.starts_with?("--")
        bools << o.cli
      end
    end
    i = 0
    while i < argv.size
      arg = argv[i]
      if takes_value.includes?(arg)
        i += 2
        next
      end
      if arg == "--dump-config"
        word = argv[i + 1]?
        argv[i] = "--dump-config=yaml" unless word && dump_format?(word)
      elsif (eq = arg.index('=')) && bools.includes?(arg[0, eq])
        argv[i] = "#{arg[0, eq]}#{BOOL_VALUE_MARK}#{arg[eq..]}"
      end
      i += 1
    end
  end

  # The format of a `--dump-config` that `load_args` deferred (`defer_dump:
  # true`), until `dump_pending` honors it; nil when none is pending.
  class_property pending_dump : Format?

  # Performs the dump a `--dump-config` asked for while `load_args` deferred
  # it — to standard output, then exits — and does nothing when none is
  # pending. For the point at which every option is registered: an
  # application's start, or a library's first use of the terminal.
  def self.dump_pending : Nil
    return unless format = @@pending_dump
    @@pending_dump = nil
    dump STDOUT, format
    exit
  end

  # Load a YAML document (string or IO) at *source*, `Source::ConfigFile` by
  # default. Accepts nested group mappings (`screen: {resize_interval: 0.5}`)
  # and/or flat dotted keys (`screen.resize_interval: 0.5`). Unknown keys are
  # ignored, or passed to the `on_unknown_key` block if there is one. A list or
  # a mapping given to an option, which takes a single value, is an `Error`.
  #
  # Pass `source: Source::Runtime` for a document the user asked to have
  # applied now — a settings file picked in a dialog — so it also replaces
  # values an env var, a flag or an earlier assignment set, which a load at
  # file precedence leaves standing.
  #
  # Every value reaches its option as the text the document wrote, so a
  # String option takes `version: 1.10` as "1.10" and an enum takes `mode:
  # off` — not as the number or the bool YAML would make of the plain scalar.
  def self.load_yaml(input : String | IO, origin : String = "YAML", source : Source = Source::ConfigFile)
    document = yaml_text(origin) do
      nodes = YAML::Nodes.parse(input).nodes
      nodes.empty? ? YAML::Any.new(nil) : textual(nodes.first, origin)
    end
    check_document document, origin
    apply_any document, source, origin
    self
  end

  # The deepest nesting a document is followed to. No configuration is
  # anywhere near it; an alias that contains itself (`a: &x {b: *x}`) is
  # endless, and reported instead of followed until the stack runs out.
  private MAX_DEPTH = 64

  private def self.too_deep(origin : String) : Error
    Error.new("cannot load #{origin}: nested deeper than #{MAX_DEPTH} levels (an alias that contains itself?)")
  end

  # *node* as a `YAML::Any` whose scalars are the text the document wrote,
  # not what YAML resolves a plain scalar to; a plain null (empty, `~`,
  # `null`) alone is nil, the loaders' "unset". Aliases and `<<` merge keys
  # are followed, as `YAML.parse` follows them.
  private def self.textual(node : YAML::Nodes::Node, origin : String, depth : Int32 = 0) : YAML::Any
    raise too_deep(origin) if depth > MAX_DEPTH
    case node
    when YAML::Nodes::Alias
      target = node.value
      target ? textual(target, origin, depth + 1) : YAML::Any.new(nil)
    when YAML::Nodes::Scalar
      YAML::Any.new(plain_null?(node) ? nil : node.value)
    when YAML::Nodes::Sequence
      YAML::Any.new(node.nodes.map { |n| textual(n, origin, depth + 1) })
    when YAML::Nodes::Mapping
      textual_mapping node, origin, depth
    else
      YAML::Any.new(nil)
    end
  end

  # `textual` of a mapping.
  private def self.textual_mapping(node : YAML::Nodes::Mapping, origin : String, depth : Int32) : YAML::Any
    hash = {} of YAML::Any => YAML::Any
    merged = [] of YAML::Any
    node.each do |k, v|
      value = textual(v, origin, depth + 1)
      if k.is_a?(YAML::Nodes::Scalar) && k.style.plain? && k.value == "<<"
        merged << value
      else
        hash[textual(k, origin, depth + 1)] = value
      end
    end
    # A merged mapping (or each of a list of them, the first winning)
    # supplies the keys the mapping doesn't give itself.
    merged.each do |m|
      (m.as_a? || [m]).each do |source|
        source.as_h?.try &.each { |k, v| hash[k] = v unless hash.has_key?(k) }
      end
    end
    YAML::Any.new(hash)
  end

  private def self.plain_null?(node : YAML::Nodes::Scalar) : Bool
    node.style.plain? && node.tag.nil? && node.value.in?("", "~", "null", "Null", "NULL")
  end

  # Runs the block, a YAML parse, with a malformed document reported as an
  # `Error` naming *origin*: rescuing `Superconf::Error` must handle every
  # malformed-config case, so a raw `YAML::ParseException` must not leak out.
  private def self.yaml_text(origin : String, & : -> YAML::Any) : YAML::Any
    yield
  rescue ex : YAML::ParseException
    raise Error.new("cannot parse #{origin}: #{ex.message}")
  end

  # Load a document already parsed (`parse_yaml`), as `load_yaml` loads its
  # text: for a program that also reads the document itself — the file's
  # own entries, kept to write back — and parses it once.
  #
  # A parsed document no longer has the text of its plain scalars, only
  # what YAML resolved them to: `version: 1.10` arrives as the float 1.1,
  # `mode: off` as false. Quote such a value in the file, or load the text.
  def self.load_yaml(document : YAML::Any, origin : String = "YAML", source : Source = Source::ConfigFile)
    check_document document, origin
    apply_any document, source, origin
    self
  end

  # Parse a YAML document (string or IO) as `load_yaml` does, without
  # applying it. Malformed text, or a document that is not a mapping of
  # options (a list, a bare scalar), is an `Error` naming *origin*; an empty
  # document, a file of comments only, is an empty configuration.
  def self.parse_yaml(input : String | IO, origin : String = "YAML") : YAML::Any
    document = yaml_text(origin) { YAML.parse input }
    check_document document, origin
    document
  end

  # Raises an `Error` naming *origin* unless *document* is a mapping or
  # empty: a top-level list or scalar sets nothing, and a program that
  # writes the file back would replace it with a mapping.
  private def self.check_document(document : YAML::Any, origin : String) : Nil
    return if document.as_h? || document.raw.nil?
    raise Error.new("cannot load #{origin}: the document is not a mapping of options")
  end

  # Load a config file by path, at *source* (see `load_yaml`). JSON is valid
  # YAML, so the same parser handles both `.yml` and `.json`.
  def self.load_file(path : String, source : Source = Source::ConfigFile)
    # Wrap a filesystem error in `Error`, like `load_yaml` wraps a parse error.
    # Rescue `IO::Error`, not just `File::Error`: a missing/unreadable file
    # raises `File::Error` (a subclass), but pointing at a *directory* (e.g.
    # `--config ~/.config/myapp/`) raises a plain `IO::Error` ("Is a directory"),
    # which `File::Error` would miss.
    # The OS error alone follows the path: `File::Error`'s message names the
    # path again ("Error opening file with mode 'r': 'PATH': …").
    content = begin
      File.read(path)
    rescue ex : IO::Error
      raise Error.new("cannot read config file #{path}: #{ex.os_error.try(&.message) || ex.message}")
    end
    content = join_surrogates content if path.downcase.ends_with?(".json")
    load_yaml content, "config file #{path}", source
  end

  # JSON *text* with each `\uD83D\uDE00`-style surrogate pair replaced by the
  # character it stands for: valid JSON, but an escape YAML refuses. Matching
  # every escape in turn keeps an escaped backslash before a `u` from being
  # taken for one.
  private def self.join_surrogates(text : String) : String
    return text unless text.valid_encoding? && text.includes?("\\u")
    text.gsub(/\\(?:u(d[89ab][0-9a-f]{2})\\u(d[c-f][0-9a-f]{2})|.)/i) do |escape, m|
      next escape unless high = m[1]?
      (0x10000 + ((high.to_i(16) - 0xd800) << 10) + (m[2].to_i(16) - 0xdc00)).chr
    end
  end

  # The default per-user config path: `$XDG_CONFIG_HOME/<app_name>/config.yml`,
  # or `~/.config/<app_name>/config.yml` when `$XDG_CONFIG_HOME` is unset.
  # *app* names another program's file in the same place — for an application
  # that reads the file of the library it is built on before its own.
  def self.default_config_path(app : String = @@app_name) : String
    xdg = ENV["XDG_CONFIG_HOME"]?
    base = xdg && !xdg.empty? ? Path[xdg] : Path.home / ".config"
    (base / app / "config.yml").to_s
  end

  # Load `default_config_path` if it exists; a no-op otherwise. Returns `self`.
  def self.load_default_file
    path = default_config_path
    load_file path if File.exists? path
    self
  end

  # Opt in to external configuration sources, in precedence order (lowest to
  # highest): a config *file*, then environment variables, then command-line
  # options. If *file* is given it is loaded; otherwise `default_config_path` is
  # loaded when it exists. Pass `file: ""` to skip file loading entirely.
  def self.configure!(file : String? = nil, *, env : Bool = true, args : Bool = true) : Nil
    if file
      load_file file unless file.empty?
    else
      load_default_file
    end
    load_env if env
    load_args if args
  end

  private def self.apply_any(any : YAML::Any, source : Source, origin : String, prefix : String = "", depth : Int32 = 0) : Nil
    raise too_deep(origin) if depth > MAX_DEPTH
    # Only the document itself has no prefix, and `check_document` let only a
    # mapping or an empty one through.
    return apply_entries(any, source, origin, prefix, depth) if prefix.empty?

    opt = @@options[prefix]?
    # A key can be an option and a group at once (`screen`, `screen.width`):
    # a mapping is then the group's.
    if group?(prefix) && (opt.nil? || any.as_h?)
      # A group's name given a value (`screen: 5`) sets none of its options;
      # say so rather than drop the entry, as a mistyped file would be.
      unless any.as_h? || any.raw.nil?
        raise Error.new("invalid value for #{prefix.inspect} (#{origin}): a group of options takes a mapping")
      end
      apply_entries any, source, origin, prefix, depth
    elsif opt
      apply_value opt, any, source, origin, prefix
    else
      @@on_unknown_key.try &.call(prefix, origin)
    end
  end

  # Applies each entry of the mapping *any*, the group *prefix* or the whole
  # document.
  private def self.apply_entries(any : YAML::Any, source : Source, origin : String, prefix : String, depth : Int32) : Nil
    any.as_h?.try &.each do |k, v|
      # A null key (`~: ...`) names nothing: skipped, rather than folded
      # into "" and its children taken for top-level entries.
      next if k.raw.nil?
      name = k.as_s? || k.raw.to_s
      key = prefix.empty? ? name : "#{prefix}.#{name}"
      apply_any v, source, origin, key, depth + 1
    end
  end

  # Sets *opt* from *any*, the value the document gives it under *key*.
  private def self.apply_value(opt : AbstractOption, any : YAML::Any, source : Source, origin : String, key : String) : Nil
    return if any.raw.nil?
    # Only a *scalar* is a settable value. A list or a mapping is an error, not
    # left to `scalar_to_s`, which would stringify its Crystal inspect form
    # (e.g. `[1, 2, 3]`) into a String option. A quoted scalar that merely
    # *looks* like a list (`key: "[1,2,3]"`) still applies.
    if any.as_a? || any.as_h?
      # As with an unparseable value (`Option#set_from_string`), one that a
      # higher-precedence source overrides anyway never trips an error.
      return if source < opt.source
      raise Error.new("invalid value for #{key.inspect} (#{origin}): an option takes a single value, not a #{any.as_a? ? "list" : "mapping"}")
    end
    apply_string opt, scalar_to_s(any), source, "#{origin} (#{key})"
  end

  # Does *name* prefix registered keys as a group does (`screen` for
  # `screen.resize_interval`)?
  private def self.group?(name : String) : Bool
    prefix = "#{name}."
    @@options.each_key.any?(&.starts_with?(prefix))
  end

  private def self.scalar_to_s(any : YAML::Any) : String
    raw = any.raw
    raw.is_a?(String) ? raw : raw.to_s
  end

  # ---- dumping ---------------------------------------------------------

  # Dump the full configuration to *io* in *format*. `:yaml`/`:json` produce
  # valid, re-loadable config files; `:env` is a sourceable shell script;
  # `:pretty` is a human table that also shows each value's source; `:report`
  # is rich JSON with full per-option metadata. YAML and JSON hold only valid
  # UTF-8: a value that is not raises `Error`, with nothing written.
  def self.dump(io : IO = STDOUT, format : Format = Format::Yaml) : Nil
    dump(io, format) { true }
  end

  # Dump the options the block selects, in *format* — e.g. only those a
  # source other than the default set, for a settings file that pins what the
  # user chose and leaves the rest to follow the defaults:
  #
  # ```
  # Superconf.dump(file) { |opt| !opt.at_default? }
  # ```
  def self.dump(io : IO = STDOUT, format : Format = Format::Yaml, & : AbstractOption -> Bool) : Nil
    selected = sorted.select { |opt| yield opt }
    ensure_encodable selected unless format.env? || format.pretty?
    case format
    in Format::Yaml   then dump_yaml io, canonical(selected)
    in Format::Json   then dump_json io, canonical(selected)
    in Format::Env    then dump_env io, canonical(selected)
    in Format::Pretty then dump_pretty io, canonical(selected)
    in Format::Report then dump_report io, selected
    end
  end

  # Raises an `Error` if a value of *opts* is not valid UTF-8, which neither
  # YAML nor JSON can hold (libyaml aborts the process on one).
  private def self.ensure_encodable(opts : Array(AbstractOption)) : Nil
    opts.each do |o|
      next if o.stringify.valid_encoding?
      raise Error.new("cannot dump option #{o.key.inspect}: its value is not valid UTF-8 (use the env format)")
    end
  end

  # The configuration as a re-loadable YAML string.
  def self.to_yaml : String
    to_yaml { true }
  end

  # The options the block selects as a re-loadable YAML string (see `dump`).
  def self.to_yaml(& : AbstractOption -> Bool) : String
    String.build { |s| dump(s, Format::Yaml) { |opt| yield opt } }
  end

  # The configuration as a re-loadable JSON string.
  def self.to_json : String
    to_json { true }
  end

  # The options the block selects as a re-loadable JSON string (see `dump`).
  def self.to_json(& : AbstractOption -> Bool) : String
    String.build { |s| dump(s, Format::Json) { |opt| yield opt } }
  end

  # The dump `Format` *word* names, in any case — `yaml`, `json`, `env` (or
  # `sh`), `pretty` (or `text`), `report` — or nil when it names none. The
  # word after a bare `--dump-config` is the flag's FORMAT only when this
  # answers one (see `load_args`); public so that a program which takes the
  # flag out of `ARGV` itself before its own parser sees the rest (Crysterm's
  # `strip_toolkit_args`) draws the same line between the format and the
  # application's next argument.
  def self.dump_format?(word : String) : Format?
    case word.downcase
    when "yaml"           then Format::Yaml
    when "json"           then Format::Json
    when "env", "sh"      then Format::Env
    when "pretty", "text" then Format::Pretty
    when "report"         then Format::Report
    end
  end

  # The `--dump-config` FORMAT: YAML when none is given; a value given with
  # `=` that names no format (`--dump-config=jsn`) is an `Error`, as a value
  # that fits no option is, rather than a silent YAML dump.
  private def self.parse_format(str : String?) : Format
    return Format::Yaml if str.nil? || str.empty?
    dump_format?(str) || raise Error.new("unknown dump format #{str.inspect} (yaml|json|env|pretty|report)")
  end

  # Emit a sourceable shell script: one `export <ENV>='value'` per option, or
  # `unset <ENV>` for a nil value, which an empty string would not reload as.
  private def self.dump_env(io : IO, opts : Array(AbstractOption)) : Nil
    opts.each do |o|
      if o.nil_value?
        io << "unset " << env_name(o) << '\n'
      else
        io << "export " << env_name(o) << '=' << shell_quote(o.stringify) << '\n'
      end
    end
  end

  # Single-quote *s* for POSIX shells, escaping embedded single quotes.
  private def self.shell_quote(s : String) : String
    "'" + s.gsub("'", %q('\'')) + "'"
  end

  # All options sorted by key.
  private def self.sorted : Array(AbstractOption)
    @@options.values.sort_by!(&.key)
  end

  # Those of *opts* (sorted) that own their value (aliases excluded), for the
  # value-listing dumps where emitting the same value under two keys would be
  # redundant. The full set, aliases included, still appears in the `report`
  # dump.
  private def self.canonical(opts : Array(AbstractOption) = sorted) : Array(AbstractOption)
    opts.reject(&.alias_target)
  end

  # A leaf in a grouped dump: an option emitted under its full *key* — either a
  # top-level (no-dot) option, or a member of a group whose name collides with a
  # top-level key (see `dump_entries`).
  private record DumpLeaf, key : String, opt : AbstractOption
  # A nested group in a grouped dump: *opts* emitted under *name* by `leaf_key`.
  private record DumpGroup, name : String, opts : Array(AbstractOption)

  # The ordered emit plan shared by the grouped YAML/JSON dumps, so the
  # top-vs-group decision lives in exactly one place. Nesting uses the *key's*
  # first dotted segment, not the option's `group`: `leaf_key` strips that same
  # prefix, so a dump nested this way re-loads back onto the original key.
  # Grouping by `group` would break the round-trip whenever a custom `group:`
  # differs from the key prefix.
  #
  # A group whose name equals a top-level scalar key can't also be a nested
  # mapping (duplicate mapping key, losing the scalar on reload), so its members
  # are emitted flat instead.
  private def self.dump_entries(o : Array(AbstractOption)) : Array(DumpLeaf | DumpGroup)
    top, dotted = o.partition { |opt| !opt.key.includes?('.') }
    top_keys = top.map(&.key).to_set
    entries = Array(DumpLeaf | DumpGroup).new
    top.each { |opt| entries << DumpLeaf.new(opt.key, opt) }
    dotted.group_by(&.key.split('.', 2).first).each do |g, gopts|
      if top_keys.includes?(g)
        gopts.each { |opt| entries << DumpLeaf.new(opt.key, opt) }
      else
        entries << DumpGroup.new(g, gopts)
      end
    end
    entries
  end

  private def self.dump_yaml(io : IO, opts : Array(AbstractOption)) : Nil
    YAML.build(io) do |y|
      y.mapping do
        dump_entries(opts).each do |e|
          case e
          in DumpLeaf
            yaml_key y, e.key
            e.opt.emit_yaml y
          in DumpGroup
            yaml_key y, e.name
            y.mapping do
              e.opts.each do |o|
                yaml_key y, o.leaf_key
                o.emit_yaml y
              end
            end
          end
        end
      end
    end
  end

  # Emits *key* as a mapping key: plain where YAML reads it back as the same
  # string, quoted where it would read as something else — `on`, `no`,
  # `null`, `010`, `1e3`, a date — and the entry would reload under another
  # name, or none. (Values of string type are always quoted; see
  # `Option#emit_yaml`.)
  private def self.yaml_key(y : YAML::Builder, key : String) : Nil
    plain = YAML::Schema::Core.parse_scalar(key) == key
    y.scalar key, style: (plain ? YAML::ScalarStyle::ANY : YAML::ScalarStyle::DOUBLE_QUOTED)
  end

  private def self.dump_json(io : IO, opts : Array(AbstractOption)) : Nil
    json_document(io) do |j|
      j.object do
        dump_entries(opts).each do |e|
          case e
          in DumpLeaf
            j.field(e.key) { e.opt.emit_json j }
          in DumpGroup
            j.field(e.name) do
              j.object do
                e.opts.each { |o| j.field(o.leaf_key) { o.emit_json j } }
              end
            end
          end
        end
      end
    end
  end

  # Builds a two-space-indented JSON document on *io*, newline-terminated as
  # the YAML and env dumps are, so a `--dump-config json` leaves the
  # terminal's prompt on a line of its own.
  private def self.json_document(io : IO, & : JSON::Builder ->) : Nil
    JSON.build(io, indent: "  ") { |j| yield j }
    io << '\n'
  end

  private def self.dump_pretty(io : IO, opts : Array(AbstractOption)) : Nil
    return if opts.empty?
    values = opts.map { |o| printable o.stringify }
    kw = {opts.max_of(&.key.size), "OPTION".size}.max
    vw = {values.max_of(&.size), "VALUE".size}.max
    io << "OPTION".ljust(kw) << "  " << "VALUE".ljust(vw) << "  SOURCE\n"
    io << "-" * kw << "  " << "-" * vw << "  ------\n"
    opts.each_with_index do |o, i|
      io << o.key.ljust(kw) << "  " << values[i].ljust(vw) << "  " << printable(o.origin) << '\n'
    end
  end

  # *str* on one line: its control characters as Crystal escapes (`\n`).
  private def self.printable(str : String) : String
    return str unless str.each_char.any?(&.control?)
    str.gsub { |c| c.control? ? c.to_s.inspect[1..-2] : c }
  end

  private def self.dump_report(io : IO, opts : Array(AbstractOption)) : Nil
    json_document(io) do |j|
      j.array do
        opts.each do |o|
          j.object do
            j.field "key", o.key
            j.field("value") { o.emit_json j }
            j.field "source", o.source.to_s
            j.field "origin", o.origin
            j.field "default", o.default_string
            j.field "group", o.group
            j.field "env", env_name(o)
            j.field "cli", o.cli
            j.field "description", o.description
            if t = o.alias_target
              j.field "alias_of", t.key
            end
          end
        end
      end
    end
  end
end
