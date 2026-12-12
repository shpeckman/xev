require "./spec_helper"

module Xev
  # Builds timer completions for `TimerHeap` specs; `Completion#deadline=`
  # is protected to the namespace.
  module HeapSpec
    def self.timer(value : Int64) : Completion
      c = Completion.new
      c.deadline = LibUring::KernelTimespec.new(tv_sec: value, tv_nsec: 0)
      c
    end

    def self.value(c : Completion?) : Int64?
      c.try &.deadline.tv_sec
    end
  end
end

private def timer(value)
  Xev::HeapSpec.timer(value.to_i64)
end

private def value(c)
  Xev::HeapSpec.value(c)
end

# `TimerHeap` is a struct, so drain through a pointer to empty the caller's copy.
private def drain(heap : Xev::TimerHeap*) : Array(Int64)
  values = [] of Int64
  while c = heap.value.delete_min
    values << value(c).not_nil!
  end
  values
end

describe Xev::TimerHeap do
  it "orders by deadline and removes a node" do
    heap = Xev::TimerHeap.new
    a, b, c, d = timer(12), timer(24), timer(7), timer(9)
    {a, b, c, d}.each { |x| heap.insert(x) }
    heap.remove(d)
    value(heap.peek).should eq 7
    drain(pointerof(heap)).should eq [7, 12, 24]
    heap.delete_min.should be_nil
  end

  it "removes the root" do
    heap = Xev::TimerHeap.new
    a, b = timer(12), timer(24)
    heap.insert(a)
    heap.insert(b)
    heap.remove(a)
    drain(pointerof(heap)).should eq [24]
  end

  it "removes a node with children" do
    heap = Xev::TimerHeap.new
    a, b, c = timer(36), timer(24), timer(12)
    {a, b, c}.each { |x| heap.insert(x) }
    heap.remove(b)
    drain(pointerof(heap)).should eq [12, 36]
  end

  it "keeps equal values" do
    heap = Xev::TimerHeap.new
    [1, 2, 3, 4].each { |v| heap.insert(timer(v)) }
    drain(pointerof(heap)).should eq [1, 2, 3, 4]
  end

  it "drains many values in order" do
    heap = Xev::TimerHeap.new
    n = 100_000
    v = 0
    n.times do |i|
      v += 1 if i % 100 == 0
      heap.insert(timer(v))
    end
    values = drain(pointerof(heap))
    values.size.should eq n
    values.each_cons_pair { |x, y| (x <= y).should be_true }
  end

  it "melds without dangling sibling links" do
    heap = Xev::TimerHeap.new
    [2, 4, 5, 1, 3].each { |v| heap.insert(timer(v)) }
    drain(pointerof(heap)).should eq [1, 2, 3, 4, 5]
  end

  it "keeps order under random inserts and removals" do
    200.times do |seed|
      rng = Random.new(seed)
      heap = Xev::TimerHeap.new
      live = [] of Xev::Completion
      1000.times do
        case rng.rand(10)
        when 0..5
          c = timer(rng.rand(50))
          heap.insert(c)
          live << c
        when 6..7
          next if live.empty?
          heap.remove(live.delete_at(rng.rand(live.size)))
        else
          next unless c = heap.delete_min
          live.delete(c).should_not be_nil
          min = live.min_of? { |x| value(x).not_nil! }
          (min.nil? || min >= value(c).not_nil!).should be_true
        end
      end
      values = drain(pointerof(heap))
      values.size.should eq live.size
      values.each_cons_pair { |x, y| (x <= y).should be_true }
    end
  end
end
