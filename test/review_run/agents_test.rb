require 'minitest/autorun'

require_relative '../../lib/review_run/manifest'
require_relative '../../lib/review_run/agents'

class AgentsTest < Minitest::Test
  def cfg(review = nil, route: 'single', **opts)
    ReviewRun::Agents::Config.from_project({ 'review' => review || opts }, route: route)
  end

  def phase(**kw)
    ReviewRun::Phase.new(**kw)
  end

  def pick(topic, current:, previous:, paused:, pool: %w[claude codex])
    ReviewRun::Agents.pick_alternate(topic: topic, current: current, previous: previous, pool: pool, paused: paused)
  end

  def test_defaults
    c = cfg({})
    assert_equal ['claude', 'claude', []], [c.mode, c.primary, c.secondaries]
    assert_equal 'opus', c.model('claude', phase(model: 'opus'))
    assert_equal 'gpt-6.2-astra', c.model('codex', phase(model: 'opus'))
    assert_equal 'xhigh', c.effort('codex', phase)
  end

  def test_project_overrides_phase
    c = cfg('agent' => 'codex', 'claude' => { 'model' => 'sonnet', 'effort' => 'high' },
            'codex' => { 'model' => 'gpt-6-astra', 'effort' => 'max' })
    assert_equal 'sonnet', c.model('claude', phase(model: 'opus'))
    assert_equal 'high', c.effort('claude', phase(effort: 'low'))
    assert_equal %w[gpt-6-astra max], [c.model('codex', phase), c.effort('codex', phase)]
  end

  def test_bad_config
    assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'gemini') }
    assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'both', 'primary' => 'x') }
    assert_raises(ReviewRun::Agents::ConfigError) { cfg({ 'agent' => 'both' }, route: 'full') }
    assert_equal 'both', cfg({ 'agent' => 'both' }, route: nil).mode
    assert_equal 'both', cfg({ 'agent' => 'both' }, route: 'findings').mode
    assert_raises(ReviewRun::Agents::ConfigError) { cfg({ 'agent' => 'gemini' }, route: nil) }
  end

  def commits(review, agents)
    cr = { 'command' => 'p:rc' }
    cr['agents'] = agents if agents
    ReviewRun::Agents::Config.commits('review' => review, 'commit_review' => cr)
  end

  def test_commits_agents
    c = commits({ 'agent' => 'all', 'primary' => 'agy', 'discovery_on' => %w[major], 'max_paused' => 1 }, nil)
    assert_equal ['alternate', %w[claude codex agy]], [c.mode, c.pool]
    c = commits({ 'agent' => 'all', 'primary' => 'agy', 'discovery_on' => %w[major], 'max_paused' => 1,
                  'agy' => { 'model' => 'm' } }, %w[agy claude])
    assert_equal ['all', %w[claude agy], 0], [c.mode, c.pool, c.max_paused]
    solo = c.solo('agy')
    assert_equal ['agy', %w[agy]], [solo.mode, solo.pool]
    assert_equal 'm', solo.model('agy', phase(model: 'opus'))
    assert_equal ['agy', %w[agy]], [commits({ 'agent' => 'claude' }, %w[agy]).mode, commits({}, %w[agy]).pool]
    [[], 'claude', %w[claude gemini]].each do |bad|
      e = assert_raises(ReviewRun::Agents::ConfigError) { commits({}, bad) }
      assert_includes e.message, 'commit_review.agents'
    end
  end

  def test_error_names_key
    e = assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'gemini') }
    assert_includes e.message, 'review.agent'
    e = assert_raises(ReviewRun::Agents::ConfigError) { cfg('primary' => 'x') }
    assert_includes e.message, 'review.primary'
  end

  def test_parity
    assert_equal 'claude', ReviewRun::Agents.parity('t139284')
    assert_equal 'codex', ReviewRun::Agents.parity('pr601')
    assert_includes %w[claude codex], ReviewRun::Agents.parity('abc')
    assert_equal ReviewRun::Agents.parity('abc'), ReviewRun::Agents.parity('abc')
  end

  def test_pick_alternate
    none = ->(_) { false }
    assert_equal 'codex', pick('t2', current: 'codex', previous: 'codex', paused: none)
    assert_equal 'codex', pick('t2', current: nil, previous: 'claude', paused: none)
    assert_equal 'claude', pick('t2', current: nil, previous: nil, paused: none)
    assert_equal 'codex', pick('t2', current: nil, previous: nil, paused: ->(a) { a == 'claude' })
    assert_equal 'claude', pick('t2', current: nil, previous: nil, paused: ->(_) { true })
  end

  def test_held
    h = ->(mode, c, x) { ReviewRun::Agents.held?(mode, %w[claude codex], 'claude' => c, 'codex' => x, 'agy' => :none) }
    assert h.('claude', :short, :none)
    refute h.('claude', :none, :long)
    assert h.('codex', :none, :long)
    refute h.('alternate', :long, :none)
    assert h.('alternate', :short, :long)
    assert h.('both', :none, :short)
    refute h.('both', :long, :none)
    assert h.('both', :long, :long)
  end

  def test_pool_defaults_and_both_alias
    assert_equal %w[claude codex agy], cfg('agent' => 'all').pool
    assert_equal %w[claude codex], cfg('agent' => 'both').pool
    assert_equal %w[claude agy], cfg('agent' => 'both', 'agents' => %w[agy claude]).pool
    assert_equal %w[codex agy], cfg('agent' => 'all').secondaries
    assert_equal 'codex', cfg('agent' => 'all', 'agents' => %w[codex agy]).primary
    assert_equal %w[codex], cfg('agent' => 'codex', 'agents' => ['bogus']).pool
    assert_equal %w[claude], cfg({}).pool
    assert cfg('agent' => 'all').multi?
    assert cfg('agent' => 'both').multi?
    refute cfg('agent' => 'alternate').multi?
  end

  def test_pool_errors
    assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'all', 'agents' => %w[claude gemini]) }
    assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'all', 'agents' => %w[claude claude]) }
    assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'all', 'agents' => []) }
    assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'alternate', 'agents' => 'claude') }
    assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'all', 'agents' => %w[codex agy], 'primary' => 'claude') }
    assert_raises(ReviewRun::Agents::ConfigError) { cfg({ 'agent' => 'all' }, route: 'full') }
    e = assert_raises(ReviewRun::Agents::ConfigError) { cfg('agent' => 'all', 'agents' => %w[claude gemini]) }
    assert_includes e.message, 'review.agents'
  end

  def test_agy_defaults
    c = cfg('agent' => 'agy')
    assert_equal %w[gemini-4-neon xhigh], [c.model('agy', phase(model: 'opus')), c.effort('agy', phase)]
    refute c.effort_set?('agy')
    assert cfg('agy' => { 'effort' => 'high' }).effort_set?('agy')
    assert_equal 'gemini-4-carbon', cfg('agy' => { 'model' => 'gemini-4-carbon' }).model('agy', phase)
  end

  def test_rotation_and_parity
    assert_equal %w[agy claude codex], ReviewRun::Agents.rotate(%w[claude codex agy], 'codex')
    assert_equal %w[claude codex], ReviewRun::Agents.rotate(%w[claude codex], 'agy')
    assert_equal 'claude', ReviewRun::Agents.parity('t139284')
    assert_equal 'codex', ReviewRun::Agents.parity('pr601')
    assert_equal 'agy', ReviewRun::Agents.parity('t5', %w[claude codex agy])
  end

  def test_pick_alternate_three
    pool = %w[claude codex agy]
    none = ->(_) { false }
    assert_equal 'agy', pick('t2', current: nil, previous: 'codex', pool: pool, paused: none)
    assert_equal 'claude', pick('t2', current: nil, previous: 'agy', pool: pool, paused: none)
    assert_equal 'codex', pick('t2', current: 'codex', previous: 'codex', pool: pool, paused: none)
    assert_equal 'claude', pick('t2', current: 'agy', previous: nil, pool: %w[claude codex], paused: none)
    assert_equal 'claude', pick('t2', current: nil, previous: 'codex', pool: pool, paused: ->(a) { a == 'agy' })
    assert_equal 'agy', pick('t2', current: nil, previous: 'codex', pool: pool, paused: ->(_) { true })
  end

  def test_held_three
    s = ->(c, x, a) { { 'claude' => c, 'codex' => x, 'agy' => a } }
    all3 = %w[claude codex agy]
    assert ReviewRun::Agents.held?('agy', %w[agy], s.(:none, :none, :short))
    refute ReviewRun::Agents.held?('alternate', all3, s.(:long, :short, :none))
    assert ReviewRun::Agents.held?('alternate', all3, s.(:long, :short, :long))
    refute ReviewRun::Agents.held?('alternate', %w[claude codex], s.(:none, :none, :long))
    assert ReviewRun::Agents.held?('all', all3, s.(:none, :none, :short))
    refute ReviewRun::Agents.held?('all', all3, s.(:long, :long, :none))
    assert ReviewRun::Agents.held?('all', all3, s.(:long, :long, :long))
    refute ReviewRun::Agents.held?('both', %w[claude codex], s.(:none, :none, :short))
  end

  def test_discovery_on_and_max_paused
    c = ->(review) { ReviewRun::Agents::Config.new({ 'agent' => 'all' }.merge(review), 'findings') }
    assert_nil c.({}).discovery_on
    assert_equal 0, c.({}).max_paused
    assert_equal %w[major redesign], c.('discovery_on' => %w[major redesign]).discovery_on
    assert_equal [], c.('discovery_on' => []).discovery_on
    assert_equal 1, c.('max_paused' => 1).max_paused
    single = ReviewRun::Agents::Config.new({ 'agent' => 'claude', 'discovery_on' => 'x', 'max_paused' => -1 }, nil)
    assert_nil single.discovery_on
    assert_equal 0, single.max_paused
    [{ 'discovery_on' => 'major' }, { 'discovery_on' => %w[identical] }, { 'discovery_on' => %w[big] },
     { 'max_paused' => -1 }, { 'max_paused' => '1' }, { 'max_paused' => 1.5 }].each do |bad|
      e = assert_raises(ReviewRun::Agents::ConfigError) { c.(bad) }
      assert_match(/\Areview\.#{bad.keys.first}: /, e.message)
    end
  end

  def test_dropped
    all3 = %w[claude codex agy]
    d = ->(agent, n, c, x, a) { ReviewRun::Agents.dropped?(agent, all3, { 'claude' => c, 'codex' => x, 'agy' => a }, n) }
    refute d.('codex', 0, :none, :none, :none)
    assert d.('codex', 0, :none, :long, :none)
    refute d.('codex', 0, :none, :short, :none)
    assert d.('codex', 1, :none, :short, :none)
    refute d.('codex', 1, :short, :short, :none)
    refute d.('codex', 1, :long, :short, :none)
    assert d.('claude', 1, :long, :short, :none)
    assert d.('codex', 2, :short, :short, :none)
    assert ReviewRun::Agents.dropped?('claude', %w[claude], { 'claude' => :short }, 1)
    refute d.('codex', 1, :none, :brief, :none)
    assert d.('codex', 1, :brief, :short, :none)
    refute d.('codex', 0, :brief, :short, :none)
  end

  def test_held_max_paused
    all3 = %w[claude codex agy]
    h = ->(n, c, x, a) { ReviewRun::Agents.held?('all', all3, { 'claude' => c, 'codex' => x, 'agy' => a }, n) }
    refute h.(1, :none, :short, :none)
    assert h.(1, :short, :short, :none)
    assert h.(1, :long, :short, :none)
    refute h.(1, :long, :long, :none)
    assert h.(1, :short, :long, :long)
    refute h.(2, :short, :short, :none)
    assert h.(2, :short, :short, :short)
    assert h.(1, :none, :brief, :none)
    assert h.(0, :none, :brief, :none)
    assert h.(2, :long, :brief, :none)
    assert ReviewRun::Agents.held?('all', %w[claude], { 'claude' => :short }, 1)
    refute ReviewRun::Agents.held?('alternate', all3, { 'claude' => :short, 'codex' => :short }, 0)
  end
end
