# frozen_string_literal: true

require "test_helper"

class WriteIdTest < Minitest::Test
  def test_monotonic_numbers_and_oldest_tracking
    ids = Tremula::WriteIds.new("sess-1")

    w1 = ids.take
    assert_equal ["sess-1", 1, 1], w1.to_a

    w2 = ids.take
    assert_equal ["sess-1", 2, 1], w2.to_a

    w3 = ids.take
    assert_equal ["sess-1", 3, 1], w3.to_a

    # Out-of-order completion: answering w2 keeps oldest at 1
    ids.answered(w2)
    w4 = ids.take
    assert_equal ["sess-1", 4, 1], w4.to_a

    # Answering w1 advances oldest to 3 (since w2 was already answered)
    ids.answered(w1)
    w5 = ids.take
    assert_equal ["sess-1", 5, 3], w5.to_a

    # Answering all remaining resets oldest on next take
    ids.answered(w3)
    ids.answered(w4)
    ids.answered(w5)
    assert_nil ids.oldest_unanswered

    w6 = ids.take
    assert_equal ["sess-1", 6, 6], w6.to_a
  end

  def test_attach_preserves_existing_opts_without_mutating_original
    ids = Tremula::WriteIds.new("s")
    wid = ids.take
    orig_opts = { "ttl_ms" => 5000 }
    req = Tremula::Request.new("set", "a.b", 42, orig_opts)

    attached = wid.attach(req)
    assert_equal({ "ttl_ms" => 5000, "write_id" => ["s", 1, 1] }, attached.opts)
    assert_equal({ "ttl_ms" => 5000 }, req.opts)
    refute orig_opts.key?("write_id")
  end

  def test_thread_safety
    ids = Tremula::WriteIds.new("concurrent")
    taken = Queue.new
    threads = 8.times.map do
      Thread.new do
        50.times do
          w = ids.take
          taken.push(w)
          ids.answered(w)
        end
      end
    end
    threads.each(&:join)

    numbers = []
    numbers << taken.pop.number until taken.empty?
    assert_equal (1..400).to_a, numbers.sort
    assert_nil ids.oldest_unanswered
  end
end
