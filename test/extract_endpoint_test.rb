# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'socket'
require 'rack'
require 'rack/mock'

require_relative '../app'

class ExtractEndpointTest < Minitest::Test
  PATH = '/api/v1/document/extract'
  PDF_PATH = File.expand_path('fixtures/two_page_template.pdf', __dir__)

  # Stands in for the Anthropic Messages API on localhost: answers every
  # request with the given JSON and keeps the parsed request bodies.
  class FakeAnthropic
    attr_reader :requests, :url

    def initialize(response)
      @server = TCPServer.new('127.0.0.1', 0)
      @url = "http://127.0.0.1:#{@server.addr[1]}"
      @requests = []
      @thread = Thread.new { loop { serve(@server.accept, JSON.generate(response)) } }
    end

    def close
      @thread.kill
      @server.close
    end

    private

    def serve(socket, body)
      length = 0
      while (line = socket.gets) && line != "\r\n"
        length = line.split(':', 2)[1].to_i if line.downcase.start_with?('content-length:')
      end
      @requests << JSON.parse(socket.read(length))
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" \
                   "Connection: close\r\n\r\n#{body}")
    ensure
      socket.close
    end
  end

  def test_missing_file_is_400
    response = post(PATH, {})

    assert_equal 400, response.status
    assert JSON.parse(response.body).key?('error')
  end

  def test_missing_api_key_is_503_and_other_endpoints_still_work
    with_env('ANTHROPIC_API_KEY' => nil) do
      response = post(PATH, 'file' => upload(PDF_PATH))

      assert_equal 503, response.status
      assert_match(/ANTHROPIC_API_KEY/, JSON.parse(response.body)['error'])

      qr = post('/api/v1/qrcode/text', 'text' => 'abc')
      assert_includes 200..299, qr.status
    end
  end

  def test_unsupported_file_and_invalid_schema_are_400
    with_api_base('http://127.0.0.1:9') do
      text_file = Tempfile.new('scan.pdf')
      text_file.write('just some text')
      text_file.flush

      [{ 'file' => upload(text_file.path) },
       { 'file' => upload(PDF_PATH), 'schema' => '{not json' },
       { 'file' => upload(PDF_PATH), 'schema' => '[]' },
       { 'file' => upload(PDF_PATH), 'schema' => 'null' }].each do |params|
        response = post(PATH, params)

        assert_equal 400, response.status
        assert JSON.parse(response.body).key?('error')
      end
    ensure
      text_file.close!
    end
  end

  def test_pdf_with_schema_goes_through_ruby_llm_to_anthropic
    output = { text: "--- page 1 ---\nHi", language: 'en', uncertain: [], data: { total: nil } }
    server = FakeAnthropic.new(anthropic_message(JSON.generate(output), 'end_turn'))
    schema = { 'type' => 'object', 'properties' => { 'total' => { 'type' => %w[number null] } } }

    response = with_api_base(server.url) do
      post(PATH, 'file' => upload(PDF_PATH), 'schema' => JSON.generate(schema))
    end

    assert_equal 200, response.status
    assert_equal JSON.parse(JSON.generate(output)), JSON.parse(response.body)
    request = server.requests.fetch(0)
    assert_equal(ENV.fetch('ANTHROPIC_MODEL', '').empty? ? 'claude-haiku-5-5' : ENV['ANTHROPIC_MODEL'], request['model'])
    assert_equal Document::ExtractService::MAX_TOKENS, request['max_tokens']
    block = request['messages'][0]['content'].find { |b| b['type'] == 'document' }
    assert_equal 'application/pdf', block['source']['media_type']
    output_schema = request['output_config']['format']['schema']
    assert_equal schema, output_schema['properties']['data']
    assert_includes output_schema['required'], 'data'
  ensure
    server&.close
  end

  def test_refusal_is_502
    server = FakeAnthropic.new(anthropic_message('', 'refusal'))

    response = with_api_base(server.url) { post(PATH, 'file' => upload(PDF_PATH)) }

    assert_equal 502, response.status
    assert_match(/content_filter/, JSON.parse(response.body)['error'])
  ensure
    server&.close
  end

  def test_unreachable_model_is_502
    response = with_api_base('http://127.0.0.1:9') { post(PATH, 'file' => upload(PDF_PATH)) }

    assert_equal 502, response.status
    assert_match(/ConnectionError/, JSON.parse(response.body)['error'])
  end

  private

  def post(path, params)
    Rack::MockRequest.new(DocBox::API).post(path, params: params)
  end

  def upload(path)
    Rack::Multipart::UploadedFile.new(path, 'application/octet-stream', true)
  end

  def anthropic_message(text, stop_reason)
    { id: 'msg_test', type: 'message', role: 'assistant', model: 'claude-haiku-5-5',
      content: [{ type: 'text', text: text }], stop_reason: stop_reason,
      usage: { input_tokens: 1, output_tokens: 1 } }
  end

  # Points RubyLLM's Anthropic provider at a local URL with a dummy key and
  # no retries, so nothing leaves the machine.
  def with_api_base(url, &)
    saved = [RubyLLM.config.anthropic_api_base, RubyLLM.config.max_retries]
    RubyLLM.config.anthropic_api_base = url
    RubyLLM.config.max_retries = 0
    with_env('ANTHROPIC_API_KEY' => 'test-key', &)
  ensure
    RubyLLM.config.anthropic_api_base, RubyLLM.config.max_retries = saved
  end

  def with_env(vars)
    saved = vars.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved.each { |k, v| ENV[k] = v }
  end
end
