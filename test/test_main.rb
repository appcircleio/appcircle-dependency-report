# frozen_string_literal: true

# ─── Coverage ─────────────────────────────────────────────────────────────────
COVERAGE_ENABLED = begin
  require 'coverage'
  Coverage.start
  true
rescue LoadError, StandardError
  false
end

# ─── Dependencies ─────────────────────────────────────────────────────────────
require 'rspec'
require 'rspec/core/formatters/base_formatter'
require 'open3'
require 'fileutils'
require 'tmpdir'
require 'stringio'
require 'rbconfig'
require 'English'

MAIN_RB      = File.expand_path('../main.rb', __dir__)
PROJECT_ROOT = File.dirname(MAIN_RB)

require_relative '../main.rb'

# ─── Custom Formatter ─────────────────────────────────────────────────────────
class ReadableFormatter < RSpec::Core::Formatters::BaseFormatter
  RSpec::Core::Formatters.register(
    self,
    :example_group_started,
    :example_group_finished,
    :example_passed,
    :example_failed,
    :example_pending,
    :dump_summary
  )

  PASS  = "\e[32;1m[ PASS ]\e[0m"
  FAIL  = "\e[31;1m[ FAIL ]\e[0m"
  ERROR = "\e[31;1m[ERROR ]\e[0m"
  SKIP  = "\e[33;1m[ SKIP ]\e[0m"

  DIVIDER     = "\e[90m#{'─' * 72}\e[0m"
  DIVIDER_FAT = "\e[90m#{'═' * 72}\e[0m"

  GROUP_COLORS = [
    "\e[34;1m",  # bold blue
    "\e[35;1m",  # bold magenta
    "\e[36;1m",  # bold cyan
    "\e[33;1m"   # bold yellow
  ].freeze

  def initialize(output)
    super
    @depth    = 0
    @failures = []
    @counts   = { passed: 0, failed: 0, pending: 0 }
  end

  def example_group_started(notification)
    group = notification.group
    if group.parent_groups.size <= 1
      output.puts if @depth.zero?
      color = GROUP_COLORS[@depth % GROUP_COLORS.size]
      output.puts "  #{color}#{group.description}\e[0m"
    else
      output.puts "    #{'  ' * (@depth - 1)}\e[90m▸ \e[0m\e[37m#{group.description}\e[0m"
    end
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1 if @depth.positive?
  end

  def example_passed(notification)
    @counts[:passed] += 1
    print_example(PASS, notification.example)
  end

  def example_failed(notification)
    @counts[:failed] += 1
    ex    = notification.example
    exc   = ex.execution_result.exception
    badge = exc.is_a?(RSpec::Expectations::ExpectationNotMetError) ? FAIL : ERROR
    print_example(badge, ex)
    @failures << notification
  end

  def example_pending(notification)
    @counts[:pending] += 1
    ex = notification.example
    output.puts "    #{'  ' * [0, @depth - 1].max}#{SKIP}  #{ex.description}"
  end

  def dump_summary(notification)
    output.puts
    output.puts DIVIDER_FAT

    unless @failures.empty?
      output.puts "\n  \e[1;31mFailures:\e[0m\n"
      @failures.each_with_index do |n, i|
        ex  = n.example
        exc = ex.execution_result.exception
        output.puts "  \e[1m#{i + 1}) #{ex.full_description}\e[0m"
        exc.message.lines.first(6).each do |line|
          output.puts "     \e[31m#{line.rstrip}\e[0m"
        end
        output.puts "     \e[90m# #{ex.location}\e[0m"
        output.puts
      end
      output.puts DIVIDER
    end

    t   = notification.examples.size
    p   = @counts[:passed]
    f   = @counts[:failed]
    s   = @counts[:pending]
    sec = format('%.3fs', notification.duration)

    parts = ["\e[32m#{p} passed\e[0m"]
    parts << "\e[31m#{f} failed\e[0m"  if f.positive?
    parts << "\e[33m#{s} pending\e[0m" if s.positive?

    overall = f.zero? ? "\e[32;1m✔  All #{t} tests passed\e[0m" : "\e[31;1m✖  #{f} of #{t} tests failed\e[0m"
    output.puts "\n  #{overall}"
    output.puts "  #{parts.join('  |  ')}  \e[90m(#{sec})\e[0m"
    output.puts DIVIDER_FAT
  end

  private

  def print_example(badge, example)
    indent = '  ' * [0, @depth - 1].max
    time   = format('%.3fs', example.execution_result.run_time)
    output.puts "    #{indent}#{badge}  #{example.description}  \e[90m(#{time})\e[0m"
  end
end

# ─── Helpers ──────────────────────────────────────────────────────────────────

# Every variable main.rb reads, so the child process never inherits one from
# the developer's shell.
SCRIPT_ENV_KEYS = %w[
  AC_MODULE
  AC_REPOSITORY_DIR
  AC_OUTPUT_DIR
  AC_PROJECT_PATH
  AC_ENV_FILE_PATH
].freeze

# Capture everything the block writes to stdout.
def capture_stdout
  original = $stdout
  $stdout  = StringIO.new
  yield
  $stdout.string
ensure
  $stdout = original
end

# Set an env var for the duration of the block, then restore it.
def with_env(key, value)
  had_key = ENV.key?(key)
  old     = ENV[key]
  value.nil? ? ENV.delete(key) : ENV[key] = value
  yield
ensure
  had_key ? ENV[key] = old : ENV.delete(key)
end

# Build a throwaway repo inside +dir+ with a stub gradlew that only echoes its
# arguments, so the script can run end to end without touching Gradle.
def build_fake_repo(dir)
  repo   = File.join(dir, 'repo')
  output = File.join(dir, 'output')
  FileUtils.mkdir_p([repo, output])
  gradlew = File.join(repo, 'gradlew')
  File.write(gradlew, "#!/bin/sh\necho \"stub gradlew $*\"\nexit 0\n")
  File.chmod(0o644, gradlew)
  { repo: repo, output: output }
end

# Run main.rb in a subprocess inside a temp dir with a stub gradlew.
# Keys set to nil are unset in the child process. Yields stdout, stderr,
# status and the temp paths.
def run_main(env = {})
  Dir.mktmpdir('dependency-report-test') do |dir|
    paths     = build_fake_repo(dir)
    env_file  = File.join(dir, 'ac_env')
    clean_env = SCRIPT_ENV_KEYS.to_h { |key| [key, nil] }
    defaults  = {
      'AC_MODULE'         => 'app',
      'AC_REPOSITORY_DIR' => paths[:repo],
      'AC_OUTPUT_DIR'     => paths[:output],
      'AC_ENV_FILE_PATH'  => env_file
    }
    out, err, status = Open3.capture3(clean_env.merge(defaults).merge(env), "#{RbConfig.ruby} #{MAIN_RB}")
    yield out, err, status, paths.merge(env_file: env_file)
  end
end

def print_coverage_report
  return unless COVERAGE_ENABLED

  result = Coverage.result
  lines  = result[MAIN_RB] || result[File.realpath(MAIN_RB)]
  if lines.nil?
    puts "\n  Coverage: main.rb was not tracked"
    return
  end

  executable = lines.compact
  covered    = executable.count { |hits| hits.positive? }
  total      = executable.size
  percent    = total.zero? ? 0.0 : (covered * 100.0 / total)
  puts format("\n  Coverage: %d/%d executable lines in main.rb (%.1f%%)", covered, total, percent)
rescue StandardError => e
  puts "\n  Coverage: unavailable (#{e.class})"
end

# ─── Tests ────────────────────────────────────────────────────────────────────

RSpec.describe 'Required libraries' do
  %w[yaml open3 fileutils pathname].each do |lib|
    it "loads '#{lib}'" do
      expect { require lib }.not_to raise_error
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#get_env_variable' do
  context 'positive paths' do
    it 'returns the value when the key is set' do
      with_env('_TEST_VAR', 'hello') { expect(get_env_variable('_TEST_VAR')).to eq('hello') }
    end

    it 'returns a whitespace-only value as-is (only "" counts as empty)' do
      with_env('_TEST_VAR', '   ') { expect(get_env_variable('_TEST_VAR')).to eq('   ') }
    end

    it 'returns a path value unchanged' do
      with_env('_TEST_VAR', '/tmp/some dir/file.txt') do
        expect(get_env_variable('_TEST_VAR')).to eq('/tmp/some dir/file.txt')
      end
    end
  end

  context 'negative paths' do
    it 'returns nil when the key is missing' do
      with_env('_TEST_VAR', nil) { expect(get_env_variable('_TEST_VAR')).to be_nil }
    end

    it 'returns nil when the value is an empty string' do
      with_env('_TEST_VAR', '') { expect(get_env_variable('_TEST_VAR')).to be_nil }
    end

    it 'raises when the key is nil' do
      expect { get_env_variable(nil) }.to raise_error(TypeError)
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe '#run_command' do
  context 'positive paths' do
    before { allow(self).to receive(:system).and_return(true) }

    it 'echoes the command with the @@[command] marker' do
      expect(capture_stdout { run_command('chmod +x gradlew') }).to include('@@[command] chmod +x gradlew')
    end

    it 'forwards the composed gradlew command to system verbatim' do
      cmd = './gradlew app:dependencies --configuration implementation >> /out/dependencyReport.txt'
      capture_stdout { run_command(cmd) }
      expect(self).to have_received(:system).with(cmd)
    end

    it 'does not raise when the command succeeds' do
      expect { capture_stdout { run_command('true') } }.not_to raise_error
    end

    it 'echoes an empty command without raising' do
      expect(capture_stdout { run_command('') }).to include('@@[command] ')
    end
  end

  context 'negative paths' do
    # A real but trivial ruby subprocess runs inside the stub so $? is genuinely
    # set. No project toolchain is ever executed.
    before do
      allow(self).to receive(:system) do |*_args|
        Kernel.system(RbConfig.ruby, '-e', 'exit 3')
        false
      end
    end

    it 'exits when the command fails' do
      expect { capture_stdout { run_command('false') } }.to raise_error(SystemExit)
    end

    it 'propagates the child exit status' do
      expect { capture_stdout { run_command('false') } }
        .to raise_error(SystemExit) { |e| expect(e.status).to eq(3) }
    end

    it 'still echoes the command before exiting' do
      output = capture_stdout do
        run_command('false')
      rescue SystemExit
        nil
      end
      expect(output).to include('@@[command] false')
    end
  end
end

# ─────────────────────────────────────────────────────────────────────────────

RSpec.describe 'main.rb as a script' do
  describe 'AC_ENV_FILE_PATH validation' do
    context 'when AC_ENV_FILE_PATH is missing' do
      it 'exits with a non-zero status' do
        run_main('AC_ENV_FILE_PATH' => nil) do |_out, _err, status|
          expect(status.exitstatus).not_to eq(0)
        end
      end

      it "reports 'Missing AC_ENV_FILE_PATH.' on stderr" do
        run_main('AC_ENV_FILE_PATH' => nil) do |_out, err, _status|
          expect(err).to include('Missing AC_ENV_FILE_PATH.')
        end
      end
    end

    context 'when AC_ENV_FILE_PATH is empty' do
      it 'exits with a non-zero status' do
        run_main('AC_ENV_FILE_PATH' => '') do |_out, _err, status|
          expect(status.exitstatus).not_to eq(0)
        end
      end

      it "reports 'Missing AC_ENV_FILE_PATH.' on stderr" do
        run_main('AC_ENV_FILE_PATH' => '') do |_out, err, _status|
          expect(err).to include('Missing AC_ENV_FILE_PATH.')
        end
      end
    end

    context 'when AC_ENV_FILE_PATH is set' do
      it 'exits with status 0' do
        run_main do |_out, err, status|
          expect(status.exitstatus).to eq(0), err
        end
      end

      it 'appends the report path to the env file' do
        run_main do |_out, _err, _status, paths|
          expect(File.read(paths[:env_file]))
            .to eq("AC_ANDROID_DEPENDENCY_REPORT_PATH=#{paths[:output]}/dependencyReport.txt\n")
        end
      end

      it 'runs the composed gradlew command (against the stub)' do
        run_main do |out, _err, _status, paths|
          expect(out).to include(
            "@@[command] ./gradlew app:dependencies --configuration implementation >> #{paths[:output]}/dependencyReport.txt"
          )
        end
      end
    end
  end

  describe 'loading main.rb as a library' do
    it 'does not execute the script body when required' do
      out, _err, status = Open3.capture3(
        SCRIPT_ENV_KEYS.to_h { |key| [key, nil] },
        RbConfig.ruby, '-e', "require '#{MAIN_RB}'; puts 'loaded'"
      )
      expect(status.exitstatus).to eq(0)
      expect(out).to include('loaded')
      expect(out).not_to include('@@[command]')
    end

    it 'defines the helper functions when required' do
      out, _err, _status = Open3.capture3(
        RbConfig.ruby, '-e',
        "require '#{MAIN_RB}'; puts %w[get_env_variable run_command].all? { |m| respond_to?(m, true) }"
      )
      expect(out).to include('true')
    end
  end
end

# ─── Runner ───────────────────────────────────────────────────────────────────
if __FILE__ == $PROGRAM_NAME
  RSpec.configure do |config|
    config.add_formatter ReadableFormatter
    config.color = true
    config.order = :defined
    config.mock_with :rspec do |mocks|
      mocks.verify_partial_doubles = false
    end
  end

  status = RSpec::Core::Runner.run(['--order', 'defined'])
  print_coverage_report
  exit status
end
