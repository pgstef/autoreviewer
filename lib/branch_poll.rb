# frozen_string_literal: true

require 'json'
require 'open3'
require 'fileutils'
require_relative 'branch_topic'

# Re-review of fork branches when they get new commits (poll.branches: true).
#
# A branch is watched while <name>/findings/br-<owner>__<branch>/ exists: the
# first review is enqueued by hand, removing the findings ends the watch. Each
# cycle lists the branches of every watched fork (git ls-remote, no token) and
# enqueues a topic once its head has changed and stayed the same for the
# project's debounce_minutes. A branch whose head is the head of an open PR is
# left to the PR review.
#
# State (its own file, apart from review-poll's):
#   {project => {topic => {"head" => sha, "pr" => true,
#                          "pending" => {"head" => sha, "since" => epoch}}}}
# "head" is the last head reviewed, enqueued or left to a PR.
class BranchPoll
  def self.ls_remote(url)
    out, status = Open3.capture2(
      { 'GIT_TERMINAL_PROMPT' => '0' },
      'git', '-c', 'http.lowSpeedLimit=1000', '-c', 'http.lowSpeedTime=30', 'ls-remote', '--heads', url,
      err: File::NULL
    )
    return nil unless status.success?

    out.lines.filter_map do |l|
      sha, ref = l.strip.split("\t", 2)
      [ref.delete_prefix('refs/heads/'), sha] if ref&.start_with?('refs/heads/')
    end.to_h
  rescue SystemCallError
    nil
  end

  attr_reader :state

  # queued: project -> topics waiting in the queue; log: message -> nil;
  # ls_remote: fork URL -> {branch => sha}, nil when the fork cannot be listed.
  def initialize(state_file:, queued:, log:, ls_remote: self.class.method(:ls_remote))
    @state_file = state_file
    @queued = queued
    @log = log
    @ls_remote = ls_remote
    @state = load_state
  end

  # pr_heads: head shas of the project's open PRs. enqueue: (project, topic) -> ok?
  def run(proj, pr_heads, enqueue:, now: Time.now)
    name = proj[:name]
    prev = @state[name].is_a?(Hash) ? @state[name] : {}
    cur = {}
    repo = proj[:source].split('/', 2).last
    watched(proj[:findings_dir]).group_by { |t| BranchTopic.parse(t).first }.each do |owner, topics|
      heads = @ls_remote.call("https://github.com/#{owner}/#{repo}.git")
      if heads.nil?
        @log.call("WARNING: #{name}: could not list branches of #{owner}/#{repo}, skipping this cycle")
        topics.each { |t| cur[t] = prev[t] if prev[t] }
        next
      end
      topics.each do |topic|
        entry = step(proj, topic, heads, prev[topic], pr_heads, enqueue, now)
        cur[topic] = entry if entry
      end
    end
    return if cur == prev

    cur.empty? ? @state.delete(name) : @state[name] = cur
    save_state
  end

  private

  def watched(findings_dir)
    return [] unless findings_dir && File.directory?(findings_dir)

    Dir.children(findings_dir).sort.select do |t|
      BranchTopic.parse(t) && File.directory?(File.join(findings_dir, t))
    end
  end

  # The new state entry of the topic; nil to forget it.
  def step(proj, topic, heads, prev, pr_heads, enqueue, now)
    name = proj[:name]
    found = BranchTopic.candidates(BranchTopic.parse(topic).last, heads.keys)
    if found.size != 1
      @log.call("#{name}: #{topic} branch #{found.empty? ? 'is gone' : 'is ambiguous'}, not watched") if prev
      return nil
    end

    head = heads[found.first]
    known = prev && prev['head']
    if pr_heads.include?(head)
      unless prev && prev['pr'] && known == head
        @log.call("#{name}: #{topic} #{head[0, 7]} is the head of an open PR, left to the PR review")
      end
      return { 'head' => head, 'pr' => true }
    end

    reviewed = reviewed_head(proj, topic)
    if known.nil? && reviewed.nil?
      @log.call("#{name}: #{topic} baseline #{head[0, 7]}")
      return { 'head' => head }
    end
    return { 'head' => head } if [known, reviewed].include?(head)

    pending = prev && prev['pending']
    unless pending.is_a?(Hash) && pending['head'] == head
      pending = { 'head' => head, 'since' => now.to_i }
      first = true
    end
    minutes = proj[:debounce_minutes].to_i
    waiting = { 'head' => known, 'pending' => pending }.compact
    if now.to_i - pending['since'].to_i < minutes * 60
      @log.call("#{name}: #{topic} new commits #{head[0, 7]}, waiting for quiet (#{minutes} min)") if first
      return waiting
    end

    if @queued.call(name).include?(topic)
      @log.call("#{name}: #{topic} new commits #{head[0, 7]}, already queued")
    elsif enqueue.call(name, topic)
      @log.call("#{name}: #{topic} new commits #{head[0, 7]}, enqueued")
    else
      @log.call("WARNING: #{name}: #{topic} enqueue failed, retrying next cycle")
      return waiting
    end
    { 'head' => head }
  end

  # Head of the last ingest (a review by hand counts), while its worktree lasts.
  def reviewed_head(proj, topic)
    meta = File.join(File.dirname(proj[:findings_dir]), 'review', topic, 'metadata.json')
    File.exist?(meta) ? JSON.parse(File.read(meta))['head_sha'] : nil
  rescue JSON::ParserError
    nil
  end

  def load_state
    return {} unless File.exist?(@state_file)

    data = JSON.parse(File.read(@state_file))
    data.is_a?(Hash) ? data : {}
  rescue JSON::ParserError
    @log.call("WARNING: corrupt state file #{@state_file}, starting fresh")
    {}
  end

  def save_state
    FileUtils.mkdir_p(File.dirname(@state_file))
    File.write(@state_file, JSON.pretty_generate(@state) + "\n")
  end
end
