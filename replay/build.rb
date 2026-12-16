# frozen_string_literal: true

require "json"
require_relative "../01-google-weather-organic-conflict/lib/google_search_parser"
require_relative "../02-ai-overview-top-stories-parser/lib/google_ai_overview_parser"

def fixture(prefix)
  File.read(Dir[File.expand_path("../#{prefix}-*/fixtures/*.html", __dir__)].fetch(0))
end

weather = fixture("01")
overview = fixture("02")
result = GoogleSearchParser.new(weather).parse
stories = GoogleAiOverviewParser.new(overview).parse.fetch(:ai_overview)
# Don't embed the archived page scripts or megabytes of thumbnail data in the viewer.
tiles = stories.fetch(:top_stories).map do |story|
  story.slice(:source, :title, :date, :link).merge(has_thumbnail: !story[:thumbnail].to_s.empty?)
end
data = {
  weather: result.fetch(:answer_box),
  wrappers: Nokogiri::HTML(weather).css("#rso .MjjYud").count,
  organic: result.fetch(:organic_results).map { |row| row.slice(:position, :source, :title, :link) },
  paragraphs: stories.fetch(:text_blocks),
  stories: tiles
}
template = File.read(File.join(__dir__, "template.html"))
output = ARGV.fetch(0, "parser-replay.html")
File.write(output, template.sub("__REPLAY__") { JSON.generate(data).gsub("<") { "\\u003c" } })
puts "Created #{output}"
