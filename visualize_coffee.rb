#!/usr/bin/env ruby
# frozen_string_literal: true

require 'csv'
require 'date'
require 'erb'
require 'json'
require 'optparse'

OZ_TO_GRAMS = 28.3495
DEFAULT_G_PER_DAY = 10.0  # fallback projection rate when no finished-bag history

options = { output: 'coffee.html' }
OptionParser.new do |opts|
  opts.banner = "Usage: #{$PROGRAM_NAME} [options]"
  opts.on("-o", "--output FILE", "Output HTML file (default: coffee.html)") { |f| options[:output] = f }
  opts.on("-h", "--help", "Show this help message") { puts opts; exit }
end.parse!

# Parse the sheet's mixed date formats explicitly (Date.parse reads "1-7-2026" as July 1
# and rejects "11-24-2025"):
#   YYYY/M/D or YYYY-M-D, M/D/YYYY or M/D/YY, and bare M/D.
# A bare M/D takes its year from `ref` (e.g. the purchase date) and rolls into the next
# year if that would put it before `ref`; with no ref it uses the current year.
def parse_date(str, ref = nil)
  s = str.to_s.strip
  return nil if s.empty?
  parts = s.split(%r{[/-]}).map(&:to_i)
  case s
  when %r{\A\d{4}[/-]\d{1,2}[/-]\d{1,2}\z}       then Date.new(parts[0], parts[1], parts[2])
  when %r{\A\d{1,2}[/-]\d{1,2}[/-]\d{4}\z}       then Date.new(parts[2], parts[0], parts[1])
  when %r{\A\d{1,2}[/-]\d{1,2}[/-]\d{2}\z}       then Date.new(2000 + parts[2], parts[0], parts[1])
  when %r{\A\d{1,2}[/-]\d{1,2}\z}
    d = Date.new(ref&.year || Date.today.year, parts[0], parts[1])
    ref && d < ref ? d.next_year : d
  else Date.parse(s)
  end
end

# Convert a size like "12 oz", "2 lbs", "1.5 lb", "907g" or "1kg" to ounces.
# A bare number is treated as ounces.
def parse_size_oz(str)
  s = str.to_s.strip.downcase
  qty = s[/\d+(?:\.\d+)?/].to_f
  case s
  when /\b(lbs?|pounds?)\b/ then qty * 16.0
  when /\d\s*kg\b|kilo/     then qty * 1000.0 / OZ_TO_GRAMS
  when /\d\s*g\b|gram/      then qty / OZ_TO_GRAMS
  else qty
  end.round(1)
end

# Load coffee data
csv_file = File.join(__dir__, 'data', 'coffee.csv')
bags = CSV.read(csv_file, headers: true).map do |row|
  bought    = parse_date(row['Purchased'])
  opened    = parse_date(row['Start Date'], bought)
  purchased = bought || opened
  finished  = parse_date(row['End Date'], opened || bought)
  {
    date:     purchased,
    opened:   opened,
    finished: finished,
    cost:     row['Cost'].to_s.gsub(/[^0-9.]/, '').to_f,
    store:    row['Store'].to_s.strip,
    name:     row['Name'].to_s.strip,
    size_oz:  parse_size_oz(row['Size']),
    rating:   row['Rating'].to_s.strip.empty? ? nil : row['Rating'].to_i
  }
end.sort_by { |b| b[:opened] || Date.new(9999) }

# Determine historical average g/day from bags with known end dates
finished_bags = bags.select { |b| b[:finished] }
historical_gpd = if finished_bags.any?
  total_g    = finished_bags.sum { |b| b[:size_oz] * OZ_TO_GRAMS }

  # Merge overlapping intervals to get actual calendar days covered
  intervals = finished_bags.map { |b| [b[:opened], b[:finished]] }.sort_by(&:first)
  total_days = 0
  merged_start = merged_end = nil

  intervals.each do |s, e|
    if merged_end.nil? || s > merged_end
      total_days += (merged_end - merged_start).to_i if merged_start
      merged_start = s
      merged_end = e
    else
      merged_end = [merged_end, e].max
    end
  end

  total_days += (merged_end - merged_start).to_i if merged_start
  total_g / total_days.to_f
else
  DEFAULT_G_PER_DAY
end

# Assign end_date to each bag (explicit or projected)
bags.each do |b|
  if b[:finished]
    b[:end_date]  = b[:finished]
    b[:projected] = false
  elsif b[:opened]
    days          = (b[:size_oz] * OZ_TO_GRAMS / historical_gpd).ceil
    b[:end_date]  = b[:opened] + days
    b[:projected] = true
  else
    b[:end_date]  = nil
    b[:projected] = true
  end
  if b[:opened] && b[:end_date]
    span             = [(b[:end_date] - b[:opened]).to_i, 1].max
    b[:days]         = span
    b[:g_per_day]    = b[:size_oz] * OZ_TO_GRAMS / span.to_f
    b[:cost_per_day] = b[:cost] / span.to_f
  else
    b[:days]         = nil
    b[:g_per_day]    = nil
    b[:cost_per_day] = nil
  end
end

# Group overlapping bags into consumption periods
groups = []
unless bags.empty?
  current_group = [bags.first]
  group_end = bags.first[:end_date]

  bags[1..].each do |bag|
    if bag[:opened].nil? || group_end.nil? || bag[:opened] < group_end
      current_group << bag
      # Don't extend group_end — keep it anchored to the first bag's end date
      # so long-running bags don't cascade everything into one mega-group
    else
      groups << current_group
      current_group = [bag]
      group_end = bag[:end_date]
    end
  end
  groups << current_group
end

group_data = groups.map do |gbags|
  start_date = gbags.map { |b| b[:opened] }.compact.min
  end_date   = gbags.map { |b| b[:end_date] }.compact.max
  projected  = gbags.any? { |b| b[:projected] }
  days       = (start_date && end_date) ? [(end_date - start_date).to_i, 1].max : nil
  {
    bags:         gbags,
    start:        start_date,
    end_date:     end_date,
    projected:    projected,
    days:         days,
    total_oz:     gbags.sum { |b| b[:size_oz] },
    total_cost:   gbags.sum { |b| b[:cost] },
    g_per_day:    gbags.sum { |b| b[:g_per_day].to_f },
    cost_per_day: gbags.sum { |b| b[:cost_per_day].to_f }
  }
end

# Monthly aggregation: spread each bag's consumption across the months it spans
monthly_grams = Hash.new(0.0)
monthly_cost  = Hash.new(0.0)

bags.each do |b|
  next unless b[:opened] && b[:end_date]
  current = b[:opened]
  while current < b[:end_date]
    month_key  = current.strftime("%Y-%m")
    month_end  = Date.new(current.year, current.month, -1) + 1
    period_end = [month_end, b[:end_date]].min
    days_in    = (period_end - current).to_i

    monthly_grams[month_key] += days_in * b[:g_per_day]
    monthly_cost[month_key]  += days_in * b[:cost_per_day]
    current = period_end
  end
end

sorted_months = monthly_grams.keys.sort

# Unique calendar days covered per month (union of all bag intervals)
monthly_covered_days = {}
sorted_months.each do |m|
  year, month_num = m.split('-').map(&:to_i)
  month_start = Date.new(year, month_num, 1)
  next_month  = month_num == 12 ? Date.new(year + 1, 1, 1) : Date.new(year, month_num + 1, 1)

  intervals = bags.filter_map do |b|
    next nil unless b[:opened] && b[:end_date]
    s = [b[:opened], month_start].max
    e = [b[:end_date], next_month].min
    s < e ? [s, e] : nil
  end.sort_by(&:first)

  covered = 0
  curr_s = curr_e = nil
  intervals.each do |s, e|
    if curr_e.nil?
      curr_s = s; curr_e = e
    elsif s <= curr_e
      curr_e = [curr_e, e].max
    else
      covered += (curr_e - curr_s).to_i
      curr_s = s; curr_e = e
    end
  end
  covered += (curr_e - curr_s).to_i unless curr_e.nil?
  monthly_covered_days[m] = [covered, 1].max
end

monthly_g_per_day    = sorted_months.map { |m| (monthly_grams[m] / monthly_covered_days[m]).round(1) }
monthly_cost_per_day = sorted_months.map { |m| (monthly_cost[m]  / monthly_covered_days[m]).round(2) }
monthly_grams_totals = sorted_months.map { |m| monthly_grams[m].round(0) }
monthly_cost_totals  = sorted_months.map { |m| monthly_cost[m].round(2) }

# Yearly aggregation
yearly_grams = Hash.new(0.0)
yearly_cost  = Hash.new(0.0)
yearly_days  = Hash.new(0)

sorted_months.each do |m|
  year = m.split('-').first.to_i
  yearly_grams[year] += monthly_grams[m]
  yearly_cost[year]  += monthly_cost[m]
  yearly_days[year]  += monthly_covered_days[m]
end

sorted_years        = yearly_grams.keys.sort
yearly_g_per_day    = sorted_years.map { |y| (yearly_grams[y] / yearly_days[y]).round(1) }
yearly_cost_per_day = sorted_years.map { |y| (yearly_cost[y]  / yearly_days[y]).round(2) }
yearly_grams_totals = sorted_years.map { |y| yearly_grams[y].round(0) }
yearly_cost_totals  = sorted_years.map { |y| yearly_cost[y].round(2) }

# Summary stats
total_bags       = bags.length
total_spent      = bags.sum { |b| b[:cost] }
total_oz         = bags.sum { |b| b[:size_oz] }
first_date       = bags.first[:opened]
total_days       = [(Date.today - first_date).to_i, 1].max
avg_g_per_day    = (total_oz * OZ_TO_GRAMS / total_days).round(1)
avg_cost_per_day = (total_spent / total_days).round(2)

def stars_html(rating)
  return '' if rating.nil?
  filled = '★' * rating
  empty  = '☆' * (5 - rating)
  "<span class=\"stars\" title=\"#{rating}/5\">#{filled}#{empty}</span>"
end

# Build purchase history rows
table_rows = bags.reverse.map do |b|
  name_html  = b[:name].empty?  ? '<em>unnamed</em>'  : ERB::Util.html_escape(b[:name])
  store_html = b[:store].empty? ? '<em>unknown</em>'  : ERB::Util.html_escape(b[:store])
  opened_str = b[:opened] ? ERB::Util.html_escape(b[:opened].strftime("%Y-%m-%d")) : '<em>not opened</em>'
  finished_str = if b[:finished]
    ERB::Util.html_escape(b[:finished].strftime("%Y-%m-%d"))
  elsif b[:opened] && b[:projected]
    "<em>~#{b[:end_date].strftime("%Y-%m-%d")} (est.)</em>"
  elsif b[:projected]
    '<em>not opened yet</em>'
  else
    '<em>in use</em>'
  end
  purchased_str = b[:date] ? ERB::Util.html_escape(b[:date].strftime("%Y-%m-%d")) : '<em>unknown</em>'
  <<~ROW
    <tr>
      <td>#{purchased_str}</td>
      <td>#{name_html}</td>
      <td>#{store_html}</td>
      <td>#{b[:size_oz]}oz (#{(b[:size_oz] * OZ_TO_GRAMS).round(0)}g)</td>
      <td>$#{'%.2f' % b[:cost]}</td>
      <td>#{opened_str}</td>
      <td>#{finished_str}</td>
      <td>#{stars_html(b[:rating])}</td>
    </tr>
  ROW
end.join

# Build consumption period rows
group_rows = group_data.map do |g|
  bag_names    = g[:bags].map { |b| b[:name].empty? ? 'unnamed' : b[:name] }.join(' + ')
  simultaneous = g[:bags].length > 1 ? ' (simultaneous)' : ''
  end_label    = g[:end_date] ? g[:end_date].strftime("%Y-%m-%d") : 'unknown'
  end_label    = "~#{end_label} (est.)" if g[:projected] && g[:end_date]
  <<~ROW
    <tr>
      <td>#{g[:start].strftime("%Y-%m-%d")} &rarr; #{end_label}</td>
      <td>#{ERB::Util.html_escape(bag_names)}#{simultaneous}</td>
      <td>#{g[:days]}</td>
      <td>#{g[:total_oz]}oz (#{(g[:total_oz] * OZ_TO_GRAMS).round(0)}g)</td>
      <td>#{g[:g_per_day].round(1)} g/day</td>
      <td>$#{'%.2f' % g[:cost_per_day]}/day</td>
    </tr>
  ROW
end.join

html_output = <<~HTML
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>Coffee Consumption Visualization</title>
  <script src="https://cdn.jsdelivr.net/npm/chart.js"></script>
  <style>
    * { box-sizing: border-box; }
    body {
      font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Oxygen, Ubuntu, sans-serif;
      max-width: 1200px;
      margin: 0 auto;
      padding: 20px;
      background: #f5f5f5;
      color: #333;
    }
    h1, h2 { color: #2c3e50; }
    .summary {
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(200px, 1fr));
      gap: 20px;
      margin-bottom: 30px;
    }
    .stat-card {
      background: white;
      padding: 20px;
      border-radius: 8px;
      box-shadow: 0 2px 4px rgba(0,0,0,0.1);
      text-align: center;
    }
    .stat-card h3 {
      margin: 0 0 10px 0;
      color: #7f8c8d;
      font-size: 0.9em;
      text-transform: uppercase;
    }
    .stat-card .value {
      font-size: 2em;
      font-weight: bold;
      color: #6f4e37;
    }
    .chart-container {
      background: white;
      padding: 20px;
      border-radius: 8px;
      box-shadow: 0 2px 4px rgba(0,0,0,0.1);
      margin-bottom: 30px;
    }
    .chart-wrapper {
      position: relative;
      height: 400px;
    }
    .coffee-table {
      width: 100%;
      border-collapse: collapse;
      background: white;
      border-radius: 8px;
      overflow: hidden;
      box-shadow: 0 2px 4px rgba(0,0,0,0.1);
      margin-bottom: 30px;
    }
    .coffee-table th, .coffee-table td {
      padding: 12px 15px;
      text-align: left;
      border-bottom: 1px solid #eee;
    }
    .coffee-table th {
      background: #6f4e37;
      color: white;
      font-weight: 600;
    }
    .coffee-table tr:hover { background: #f8f9fa; }
    .footer {
      margin-top: 20px;
      text-align: center;
      font-size: 14px;
    }
    .stars { color: #f0a500; letter-spacing: 1px; }
  </style>
</head>
<body>
  <h1>Coffee Consumption Visualization</h1>

  <div class="summary">
    <div class="stat-card">
      <h3>Total Bags</h3>
      <div class="value">#{total_bags}</div>
    </div>
    <div class="stat-card">
      <h3>Total Spent</h3>
      <div class="value">$#{'%.2f' % total_spent}</div>
    </div>
    <div class="stat-card">
      <h3>Avg g/day</h3>
      <div class="value">#{avg_g_per_day}</div>
    </div>
    <div class="stat-card">
      <h3>Avg Cost/Day</h3>
      <div class="value">$#{'%.2f' % avg_cost_per_day}</div>
    </div>
  </div>

  <div class="chart-container">
    <h2>Grams per Day by Month</h2>
    <div class="chart-wrapper">
      <canvas id="monthlyGramsChart"></canvas>
    </div>
  </div>

  <div class="chart-container">
    <h2>Cost per Day by Month</h2>
    <div class="chart-wrapper">
      <canvas id="monthlyCostChart"></canvas>
    </div>
  </div>

  <h2>Consumption Periods</h2>
  <table class="coffee-table">
    <thead>
      <tr>
        <th>Period</th>
        <th>Bag(s)</th>
        <th>Days</th>
        <th>Total Size</th>
        <th>Usage Rate</th>
        <th>Cost Rate</th>
      </tr>
    </thead>
    <tbody>
#{group_rows}
    </tbody>
  </table>

  <h2>Purchase History</h2>
  <table class="coffee-table">
    <thead>
      <tr>
        <th>Purchased</th>
        <th>Name</th>
        <th>Store</th>
        <th>Size</th>
        <th>Cost</th>
        <th>Opened</th>
        <th>Finished</th>
        <th>Rating</th>
      </tr>
    </thead>
    <tbody>
#{table_rows}
    </tbody>
  </table>

  <div class="footer">
    <a href="/">Back to Index</a>
  </div>

  <script>
    const monthlyLabels = #{sorted_months.to_json};
    const monthlyGPerDay = #{monthly_g_per_day.to_json};
    const monthlyCostPerDay = #{monthly_cost_per_day.to_json};
    const monthlyGramsTotals = #{monthly_grams_totals.to_json};
    const monthlyCostTotals = #{monthly_cost_totals.to_json};

    new Chart(document.getElementById('monthlyGramsChart').getContext('2d'), {
      type: 'bar',
      data: {
        labels: monthlyLabels,
        datasets: [{
          label: 'g/day',
          data: monthlyGPerDay,
          backgroundColor: 'rgba(111, 78, 55, 0.7)',
          borderColor: 'rgba(111, 78, 55, 1)',
          borderWidth: 1
        }]
      },
      options: {
        responsive: true,
        maintainAspectRatio: false,
        plugins: {
          legend: { display: false },
          tooltip: {
            callbacks: {
              label: function(ctx) {
                return [
                  'Avg: ' + ctx.raw + ' g/day',
                  'Total: ' + monthlyGramsTotals[ctx.dataIndex] + ' g'
                ];
              }
            }
          }
        },
        scales: {
          y: { beginAtZero: true, title: { display: true, text: 'Grams per Day' } },
          x: { title: { display: true, text: 'Month' } }
        }
      }
    });

    new Chart(document.getElementById('monthlyCostChart').getContext('2d'), {
      type: 'bar',
      data: {
        labels: monthlyLabels,
        datasets: [{
          label: '$/day',
          data: monthlyCostPerDay,
          backgroundColor: 'rgba(46, 204, 113, 0.7)',
          borderColor: 'rgba(46, 204, 113, 1)',
          borderWidth: 1
        }]
      },
      options: {
        responsive: true,
        maintainAspectRatio: false,
        plugins: {
          legend: { display: false },
          tooltip: {
            callbacks: {
              label: function(ctx) {
                return [
                  'Avg: $' + ctx.raw.toFixed(2) + '/day',
                  'Total: $' + monthlyCostTotals[ctx.dataIndex].toFixed(2)
                ];
              }
            }
          }
        },
        scales: {
          y: { beginAtZero: true, title: { display: true, text: '$ per Day' } },
          x: { title: { display: true, text: 'Month' } }
        }
      }
    });
  </script>
</body>
</html>
HTML

File.write(options[:output], html_output)
puts "Generated: #{options[:output]}"
puts "  Total bags: #{total_bags}"
puts "  Total spent: $#{'%.2f' % total_spent}"
puts "  Avg g/day: #{avg_g_per_day}"
puts "  Avg cost/day: $#{'%.2f' % avg_cost_per_day}"
