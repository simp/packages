#!/usr/bin/env ruby
# frozen_string_literal: true

# List the binary RPMs that make up a SIMP yum repository, for
# .github/workflows/repodata.yml.
#
# For each component pinned in simp-core's Puppetfile.pinned, find its GitHub
# Release and pick, for each requested dist (el8, el9, ...), the newest build
# of every binary RPM attached to it:
#
# * a SIMP component (anything that isn't a third-party module) is released
#   on its own repository, under its pinned `:tag`;
# * a third-party module is released on simp/packages as
#   `pupmod-<author>-<name>-<version>-<release>`, built from its pin by
#   release_third_party_rpms.yml. The version is the one in the module's
#   metadata.json at its pin, and the highest <release> wins.
#
# With `--simp-core-release TAG`, the RPMs attached to simp/simp-core's
# release TAG (the `simp` and `simp-extras` metapackages) are listed too.
#
# Where a release holds several builds of the same package (a rebuild adds
# `-2` RPMs beside the `-1` ones), only the newest is listed. Source RPMs are
# left out.
#
# Prints one line per RPM: `<dist> TAB <path>`, where
# https://github.com/<path> is the RPM's download URL. Fails, listing every
# problem, if any component has no release or no RPM for a requested dist.
#
# Usage: repodata_rpms.rb [--simp-core-release TAG] PUPPETFILE DIST [DIST ...]
#
# Needs an authenticated `gh` CLI.

require 'json'
require 'open3'
require 'optparse'
require_relative 'pinned_puppetfile'

# Pins under this moduledir aren't packaged as RPMs (simp-doc)
UNPACKAGED_DIR = 'src'

# Repository that holds the third-party module releases
PACKAGES_REPO = 'simp/packages'

RPM_RE = %r{\A(?<name>.+)-(?<version>[^-]+)-(?<release>[^-]+)\.(?<dist>el\d+)\.(?<arch>[^.]+)\.rpm\z}

def gh_api(path, jq: nil, paginate: false)
  cmd = ['gh', 'api']
  cmd << '--paginate' if paginate
  cmd << path
  cmd += ['--jq', jq] if jq
  out, err, status = Open3.capture3(*cmd)
  raise "gh api #{path}: #{err.strip}" unless status.success?

  out
end

# Compares RPM versions or releases: numerically where both look like
# versions, as strings otherwise
def evr_key(version, release)
  [version, release].map do |v|
    Gem::Version.new(v)
  rescue ArgumentError
    v
  end
end

def newer?(a, b)
  (evr_key(a[:version], a[:release]) <=> evr_key(b[:version], b[:release])) == 1
rescue ArgumentError, NoMethodError
  [a[:version], a[:release]].join('-') > [b[:version], b[:release]].join('-')
end

# The newest binary RPM of each package, per dist and arch, from a list of
# release asset download URLs
def newest_rpms(urls)
  newest = {}
  urls.each do |url|
    file = File.basename(url)
    next if file.end_with?('.src.rpm')

    m = RPM_RE.match(file)
    next unless m

    rpm = { url: url, name: m[:name], version: m[:version], release: m[:release], dist: m[:dist], arch: m[:arch] }
    key = [rpm[:name], rpm[:dist], rpm[:arch]]
    newest[key] = rpm if newest[key].nil? || newer?(rpm, newest[key])
  end
  newest.values
end

usage = "Usage: #{File.basename($PROGRAM_NAME)} [--simp-core-release TAG] PUPPETFILE DIST [DIST ...]"
simp_core_release = nil
OptionParser.new(usage) do |o|
  o.on('--simp-core-release TAG', 'Also list the RPMs of simp/simp-core release TAG') { |t| simp_core_release = t }
end.parse!

puppetfile, *dists = ARGV
abort usage if puppetfile.nil? || dists.empty?

# Every simp/packages release: tag => asset download URLs
packages_releases = gh_api(
  "repos/#{PACKAGES_REPO}/releases?per_page=100",
  paginate: true,
  jq: '.[] | {tag: .tag_name, urls: [.assets[].browser_download_url]}',
).lines.to_h do |line|
  r = JSON.parse(line)
  [r['tag'], r['urls']]
end

errors = []
listed = []

# Lists the newest RPMs among `urls` for every requested dist
add_rpms = lambda do |name, source, urls|
  rpms = newest_rpms(urls)
  dists.each do |dist|
    found = rpms.select { |r| r[:dist] == dist }
    if found.empty?
      errors << "#{name}: no #{dist} RPM in #{source}"
      next
    end

    found.each do |r|
      raise "unexpected download URL #{r[:url]}" unless r[:url].start_with?('https://github.com/')

      listed << [dist, r[:url].delete_prefix('https://github.com/')]
    end
  end
  warn "#{name}: #{source}"
end

PinnedPuppetfile.new(puppetfile).modules.each do |m|
  if m[:moduledir] == UNPACKAGED_DIR
    warn "#{m[:name]}: not packaged as an RPM; skipped"
    next
  end

  begin
    repo = PinnedPuppetfile.repo(m)

    if PinnedPuppetfile.third_party?(m)
      ref = m[:tag] ? "refs/tags/#{m[:tag]}" : m[:ref]
      raise 'pinned without :tag or :ref' unless ref

      metadata = JSON.parse(gh_api("repos/simp/#{repo}/contents/metadata.json?ref=#{ref}", jq: '.content').unpack1('m'))
      prefix = "pupmod-#{m[:name]}-#{metadata['version']}-"
      tags = packages_releases.keys.select { |t| t.start_with?(prefix) && t.delete_prefix(prefix).match?(%r{\A\d+\z}) }
      raise "no #{PACKAGES_REPO} release #{prefix}<N>; run release_third_party_rpms.yml" if tags.empty?

      tag = tags.max_by { |t| t.delete_prefix(prefix).to_i }
      source = "#{PACKAGES_REPO} #{tag}"
      urls = packages_releases[tag]
    else
      raise "pinned to #{(m[:ref] || m[:branch]).inspect}, not a release :tag" unless m[:tag]

      source = "simp/#{repo} #{m[:tag]}"
      urls = gh_api("repos/simp/#{repo}/releases/tags/#{m[:tag]}", jq: '.assets[].browser_download_url').lines.map(&:strip)
    end

    add_rpms.call(m[:name], source, urls)
  rescue StandardError => e
    errors << "#{m[:name]}: #{e.message}"
  end
end

if simp_core_release
  begin
    urls = gh_api("repos/simp/simp-core/releases/tags/#{simp_core_release}", jq: '.assets[].browser_download_url').lines.map(&:strip)
    add_rpms.call('simp-core', "simp/simp-core #{simp_core_release}", urls)
  rescue StandardError => e
    errors << "simp-core: #{e.message}"
  end
end

unless errors.empty?
  warn "\n#{errors.size} problem(s):"
  errors.each { |e| warn "  #{e}" }
  exit 1
end

listed.sort.uniq.each { |dist, path| puts "#{dist}\t#{path}" }
