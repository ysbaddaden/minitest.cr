require "option_parser"
require "wait_group"
require "./result"
require "./reporter"
require "./runnable"
require "./test"
require "./spec"

module Minitest
  class Options
    property? chaos : Bool
    property? verbose : Bool
    property workers : Int32
    getter pattern : String | Regex | Nil
    getter seed : UInt32
    property? junit : String?
    property? color : Bool = Colorize.enabled?
    property? fail_fast : Bool

    def initialize
      @chaos = false
      @verbose = false
      @workers = {% if Fiber.has_constant?(:ExecutionContext) %}
                   Fiber::ExecutionContext.default_workers_count
                 {% else %}
                   1
                 {% end %}
      @seed = ENV["SEED"]?.try(&.to_u32) || Random.rand(0_u32..0xFFFF_u32)
      @fail_fast = false
    end

    def pattern=(pattern : String)
      if pattern =~ %r(\A/(.+?)/\Z)
        @pattern = Regex.new($1)
      else
        @pattern = pattern
      end
    end

    def seed=(seed : String | UInt32)
      @seed = seed.to_u32
    end

    def to_s(io : IO) : Nil
      io << "Run options: --seed "
      seed.to_s(io)

      if verbose?
        io << " --verbose"
      end

      if chaos?
        io << " --chaos"
      end

      if fail_fast?
        io << " --fail_fast"
      end

      io << " --parallel "
      @workers.to_s(io)

      if pattern = @pattern
        io << " --name "
        pattern.inspect(io)
      end

      io << "\n"
    end
  end

  def self.options : Options
    @@options ||= Options.new
  end

  def self.process_args(args : Enumerable(String)) : Nil
    OptionParser.parse(args) do |opts|
      opts.banner = "minitest options"

      opts.on("-h", "--help", "Display this help") do
        puts opts
        exit(0)
      end

      opts.on("-s SEED", "--seed SEED", "Sets random seed. Also via SEED environment variable.") do |seed|
        options.seed = seed.to_u32
      end

      opts.on("-v", "--verbose", "Show progress processing files.") do
        options.verbose = true
      end

      opts.on("-j PATH", "--junit PATH", "Generate junit report.") do |path|
        options.junit = path
      end

      opts.on("--color", "Enable ANSI colored output.") do
        options.color = true
      end

      opts.on("--no-color", "Disable ANSI colored output.") do
        options.color = false
      end

      opts.on("-p COUNT", "--parallel COUNT", "Number of parallel workers (defaults to number of logical CPUs).") do |workers|
        options.workers = workers.to_i.clamp(1..)
      end

      opts.on("-c", "--chaos", "Shuffle all tests from all test suites.") do
        options.chaos = true
      end

      opts.on("-n PATTERN", "--name PATTERN", "Filter run on /pattern/ or string.") do |pattern|
        options.pattern = pattern
      end

      opts.on("--fail-fast", "Stop running tests after first failure.") do
        options.fail_fast = true
      end
    end
  end

  class_property reporter : AbstractReporter do
    CompositeReporter.new(options).tap do |reporter|
      reporter << SummaryReporter.new(options)
      reporter << ProgressReporter.new(options)
      if path = options.junit?
        reporter << JunitReporter.new(path, options)
      end
    end
  end

  def self.run(args = nil) : Bool
    process_args(args) if args
    puts options

    Colorize.enabled = options.color?

    channel = Channel(Array(Runnable::Data) | Runnable::Data).new(options.workers * 4)
    wg = WaitGroup.new

    # makes sure that reporter is initialized before spawning workers:
    raise "BUG: no minitest reporter" unless self.reporter

    {% if Fiber.has_constant?(:ExecutionContext) %}
      if options.workers > 1
        Fiber::ExecutionContext.default.resize(options.workers)
      end
    {% end %}

    options.workers.times do |i|
      wg.spawn(name: "minitest:worker-#{i}") do
        worker_loop(channel)
      end
    end
    reporter.start
    randomize_and_run_tests(channel)
    wg.wait

    if options.fail_fast? && !reporter.passed?
      reporter.report
      return reporter.passed?
    end

    reporter.report
    reporter.passed?
  ensure
    after_run.each(&.call)
    reporter.passed?
  end

  private def self.worker_loop(channel) : Nil
    while value = channel.receive?
      case value
      in Array
        value.each do |test|
          suite, name, proc = test
          suite.new(reporter).run_one(name, proc)
        end
      in Runnable::Data
        suite, name, proc = value
        suite.new(reporter).run_one(name, proc)
      end

      if options.fail_fast? && !reporter.passed?
        channel.close
        break
      end
    end
  end

  private def self.randomize_and_run_tests(channel) : Nil
    random = Random::PCG32.new(options.seed.to_u64)

    if options.chaos?
      # collect & shuffle all tests for all suites:
      Runnable.runnables
        .reduce([] of Runnable::Data) { |tests, suite| tests + suite.collect_tests }
        .shuffle!(random)
        .each { |test| channel.send(test) }
    else
      # shuffle each suite, then shuffle tests for each suite:
      Runnable.runnables.shuffle!(random).each do |suite|
        suite
          .collect_tests
          .shuffle!(random)
          .each { |test| channel.send(test) }
      end
    end

    channel.close
  rescue Channel::ClosedError
    # Handle fail fast
  end

  def self.after_run : Array(Proc(Nil))
    @@after_run ||= [] of ->
  end

  def self.after_run(&block : ->) : Nil
    after_run << block
  end

  def self.exit(status : Int32 = 1) : NoReturn
    after_run.each(&.call)
    ::exit status
  end
end
