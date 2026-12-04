#!/usr/bin/ruby
#
# This scipt is designed to work with mock 1.2.0+

require 'date'
require 'uri'
require 'shellwords'

class Mock
  attr_reader :root

  def initialize(options = {})
    @root = options[:root]
  end

  def home
    @home ||= chroot("cd ~ && pwd", :quiet => true).strip
  end

  def install(*cmd)
    command("--install", cmd)
  end

  def downgrade(*cmd)
    command("--pm-cmd downgrade", cmd)
  end

  def chroot(*cmd)
    command("--unpriv --chroot", cmd)
  end

  def copyout(*cmd)
    command("--copyout", cmd)
  end

  def command(*cmd)
    cmd.last.flatten!
    cmd.last.map! {|c| (c.kind_of?(String) && c =~ /[ ~*]/) ? "'#{c}'" : c}
    options = cmd.flatten!.last.kind_of?(Hash) ? cmd.pop : {}

    mock_command = %w(mock)
    mock_command += ['-r', root] if root
    mock_command += %w(-q) if options[:quiet]
    mock_command += %w(--enable-network)
    mock_command += cmd

    p mock_command.compact.join ' ' if ENV['DEBUG']
    `#{mock_command.compact.join ' '}`
  end
end

mock = Mock.new :root => 'ruby'

mock.install %w(make autoconf gcc ruby rubygems rubygem-json ruby-devel git)

GITURL = URI.parse("https://github.com/ruby/ruby")
mock.chroot "git clone #{GITURL} ~/ruby"
make_snapshot_log = mock.chroot "cd ~/ruby && tool/make-snapshot -packages=xz -keep_temp tmp #{ENV['VERSION']}"

revision_match = make_snapshot_log.lines[0].match /@(.*)$/
if !revision_match || (ruby_revision = revision_match[1].strip[0, 10]).empty?
  raise <<~HEREDOC
    make-snapshot output format different then expected. Revision hasn't been detected.

    ~~~
    #{make_snapshot_log}
    ~~~
  HEREDOC
end

ruby_archives = mock.chroot "ls ~/ruby/tmp | grep xz", :quiet => true
ruby_archive = ruby_archives.split.find {|ra| ra =~ /#{ruby_revision}/} || ruby_archives.split.find {|ra| ra =~ /#{ENV['VERSION']}/}

mock.copyout "~/ruby/tmp/#{ruby_archive}", "."

snapshot_directory = make_snapshot_log.lines[1][/'(.*)'/, 1]
if snapshot_directory.empty?
  raise <<~HEREDOC
    make-snapshot output format different then expected. Snapshot directory hasn't been detected.

    ~~~
    #{make_snapshot_log}
    ~~~
  HEREDOC
end
snapshot_directory = mock.chroot "find #{File.dirname snapshot_directory} -mindepth 1 -maxdepth 1 | head -1"
snapshot_directory.strip!

default_gems = mock.chroot "cd #{snapshot_directory}" + %q[ && find {lib,ext} -name *.gemspec -exec ruby -e "Gem::Specification.load(%({})).tap {|s| puts %(\"#{s.name}\" => \"#{s.version}\",)}" \; 2> /dev/null]
puts default_gems.lines.sort.join if ENV['DEBUG']
default_gems = "{#{default_gems}}"
default_gems = eval(default_gems)

bundled_gems = mock.chroot %Q[cd #{snapshot_directory} && cat gems/bundled_gems]
puts bundled_gems if ENV['DEBUG']
bundled_gems.gsub!(/\shttp.*/, '')
bundled_gems = bundled_gems.lines.delete_if {|l| l.strip.empty? || l.start_with?(?#)}
bundled_gems = bundled_gems.map {|l| l.split}
bundled_gems = bundled_gems.to_h

rubygems_version = mock.chroot "cd #{snapshot_directory} && grep -m1 -E \"^[[:space:]]*VERSION[[:space:]]*=\" lib/rubygems.rb", :quiet => true
puts rubygems_version if ENV['DEBUG']
rubygems_version = rubygems_version[/VERSION\s*=\s*["']([^"']+)["']/, 1] or raise "Failed to parse the RubyGems version"

vendored_paths = mock.chroot "cd #{snapshot_directory} && find . -type d -name vendor -exec find {} -mindepth 1 -maxdepth 1 \\;", :quiet => true
puts vendored_paths if ENV['DEBUG']
vendored_paths = vendored_paths.lines
vendored_paths = vendored_paths.map {|path| path.chomp.delete_prefix("./")}
vendored_paths = vendored_paths.delete_if {|path| File.basename(path).start_with?(?.)}

ignored_vendored_paths = %w[
  spec/bundler/support/vendor/compact_index
]
vendored_paths -= ignored_vendored_paths

vendored_libraries = mock.chroot "cd #{snapshot_directory} && grep -r -E \"^[[:space:]]*VERSION[[:space:]]*=\" #{vendored_paths.join(" ")} /dev/null", :quiet => true
puts vendored_libraries if ENV['DEBUG']
vendored_libraries = vendored_libraries.lines.map do |line|
  path, version = line.chomp.split(?:, 2)

  vendored_library_path = vendored_paths.find {|candidate| path.start_with?(candidate + "/")}
  vendored_paths.delete(vendored_library_path)

  prefix = vendored_library_path[%r{\A[^/]+/([^/]+)/vendor/}, 1]
  library = File.basename(vendored_library_path, ".*").gsub(?-, ?_)
  version = version[/VERSION\s*=\s*["']([^"']+)["']/, 1] or raise "Failed to parse the version of the vendored #{library}"

  ["#{prefix}_#{library}", version]
end.to_h

vendored_libraries["rubygems"] = rubygems_version

# Cleanup snapshot temporary directory. All data has been mined at this stage.
mock.chroot %Q[rm -rf #{File.dirname snapshot_directory}]

ruby_spec = File.read('ruby.spec')

# Fix Ruby revision.
ruby_revision_old = ruby_spec[/%global revision (.*)$/, 1]
ruby_spec.gsub!(/#{ruby_revision_old}/, ruby_revision)

# Update changelog date. This date is used by RPM as a source for
# SOURCE_DATE_EPOCH, influencing the date in NVR.
current_date = Date.today.strftime("%a %b %d %Y")
ruby_spec.sub!(/(%changelog\n?\*) (\w{3} \w{3} \d{2} \d{4})/, "\\1 #{current_date}")

# Fix library / gem versions.
remaining_libraries = default_gems.merge(bundled_gems).merge(vendored_libraries).reject do |name, version|
  reject = false

  underscore_name = name.gsub(?-, ?_)
  ruby_spec.gsub!(/ #{underscore_name}_version \d.*/) do |match|
    reject = true
    " #{underscore_name}_version #{version}"
  end

  reject
end

unless remaining_libraries.empty?
  puts "!!! The following libraries / gems should possibly be added into ruby.spec file:"
  remaining_libraries.sort.each {|name, version| puts "#{name} - #{version}"}
end

unmentioned_libraries = vendored_paths.reject do |library|
  name = File.basename(library, ".*")
  ruby_spec.include?(name) || ruby_spec.include?(name.gsub(?-, ?_))
end

unless unmentioned_libraries.empty?
  puts "!!! The following vendored libraries / gems should possibly be mentioned in ruby.spec file:"
  unmentioned_libraries.sort.each {|library| puts library}
end

File.open('ruby.spec', "w") {|file| file.puts ruby_spec }

