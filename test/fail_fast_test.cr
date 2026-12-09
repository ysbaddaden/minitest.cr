require "../src/autorun"

class FailFastTest < Minitest::Test
  MUTEX       = Sync::Mutex.new
  BINARY_PATH = File.expand_path("fail_fast_#{Random::Secure.hex(3)}_test", __DIR__)
  SOURCE_PATH = BINARY_PATH + ".cr"
  TOTAL_TESTS = 200
  WORKERS     =  20

  {% if flag?(:interpreted) %}
    def setup
      skip "Process doesn't work in the Crystal interpreter (the VM waits forever for SIGCHLD)"
    end
  {% else %}
    def setup
      MUTEX.synchronize do
        return if File.exists?(BINARY_PATH)

        test_failures = String.build do |str|
          (TOTAL_TESTS - 1).times do |i|
            str << %(  def test_failure_#{i}\n)
            str << %(    flunk "failure #{i}"\n)
            str << %(  end\n)
          end
        end
        File.write(SOURCE_PATH, <<-CRYSTAL)
          require "../src/autorun"

          class FailFastFixtureTest < Minitest::Test
            def test_success
            end

            #{test_failures}
          end
          CRYSTAL

        crystal = ENV.fetch("CRYSTAL", "crystal")
        args = ["build", SOURCE_PATH, "-o", BINARY_PATH]
        stderr = IO::Memory.new

        unless Process.run(crystal, args, error: stderr).success?
          STDERR.puts "Failed to build fail fast test:"
          STDERR.puts stderr.rewind.to_s
          Minitest.exit(1)
        end
      end
    end

    Minitest.after_run do
      File.delete(BINARY_PATH) if File.exists?(BINARY_PATH)
      File.delete(SOURCE_PATH) if File.exists?(SOURCE_PATH)
    end
  {% end %}

  def test_stops_after_first_failures_with_parallel_workers
    stdout = execute("--fail-fast", "--parallel", WORKERS.to_s, "--seed", "12345", pass: false)

    assert_match "--fail_fast", stdout
    assert_match "--parallel #{WORKERS}", stdout

    count = summary_test_count(stdout)
    assert count < TOTAL_TESTS, "expected --fail-fast to run fewer than #{TOTAL_TESTS} tests, but ran #{count}"
    assert count <= WORKERS, "expected --fail-fast to stop after at most #{WORKERS} in-flight tests, but ran #{count}"
  end

  def test_runs_all_tests_with_parallel_workers_without_fail_fast
    stdout = execute("--parallel", WORKERS.to_s, "--seed", "12345", pass: false)

    assert_equal TOTAL_TESTS, summary_test_count(stdout)
  end

  private def summary_test_count(stdout : String) : Int32
    match = stdout.match(/(\d+) tests, \d+ failures, \d+ errors, \d+ skips/) ||
            flunk("expected a summary line in the output but got:\n#{stdout}")
    match[1].to_i
  end

  private def execute(*args, pass = true)
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    rs =
      {% if flag?(:interpreted) %}
        Process.run(CRYSTAL, ["i", SOURCE_PATH, "--", *args], output: stdout, error: stderr)
      {% else %}
        Process.run(BINARY_PATH, args, output: stdout, error: stderr)
      {% end %}
    if pass
      assert rs.success?, "expected run to pass, but it failed:\n#{stderr.rewind}"
    else
      refute rs.success?, "expected run to fail, but it passed"
    end

    stdout.rewind
    stdout.to_s
  end
end
