# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

load File.expand_path('../dot_local/bin/executable_gh-calls-report', __dir__)

RSpec.describe GhCallsReport do
  def line(time, caller_names, command, cwd: '/w')
    [time, '1', caller_names, cwd, command].join("\t")
  end

  let(:calls) do
    described_class.parse([
      line('2026-11-29T03:21:05.100Z', 'ruby<bash', 'api graphql'),
      line('2026-11-29T03:21:05.200Z', 'ruby<bash', 'api graphql'),
      line('2026-11-29T03:21:40.000Z', 'ruby<bash', 'pr view'),
      line('2026-11-29T03:21:41.000Z', 'node<claude', 'pr list'),
      line('2026-11-29T09:00:00.000Z', 'node<claude', 'pr list'),
      'garbage line',
      ''
    ])
  end

  it 'skips lines that are not journal entries' do
    expect(calls.size).to eq(5)
  end

  it 'ranks minutes by calls and names the top callers in each' do
    minute, count, callers = described_class.busiest_minutes(calls, 1).first

    expect([minute, count]).to eq(['2026-11-29T03:21', 4])
    expect(callers).to eq([['ruby<bash', 3], ['node<claude', 1]])
  end

  it 'limits a report to a UTC time-of-day window' do
    expect(described_class.within(calls, '03:00', '04:00').size).to eq(4)
    expect(described_class.within(calls, '05:00', nil).size).to eq(1)
  end

  it 'totals by command, biggest first' do
    expect(described_class.totals(calls, &:command).first).to eq(['api graphql', 2])
  end

  it 'says so when the journal is empty' do
    expect(described_class.render([], top: 5)).to eq("no calls in the journal\n")
  end

  it 'reads one day of a journal directory through run' do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, '2026-11-29.tsv'), calls.map { |c| line(c.time, c.callers, c.command) }.join("\n") << "\n")
      File.write(File.join(dir, '2026-11-30.tsv'), line('2026-11-30T01:00:00.000Z', 'x', 'pr list') << "\n")
      out = StringIO.new

      status = described_class.run(['--dir', dir, '--date', '2026-11-29', '--top', '2'], out: out)

      expect(status).to eq(0)
      expect(out.string).to include('5 calls', '2026-11-29T03:21     4  ruby<bash 3, node<claude 1')
    end
  end

  it 'fails with a hint when there is no journal directory' do
    expect { described_class.run(['--dir', '/nonexistent/gh-calls']) }
      .to output(/no journal at/).to_stderr
  end
end
