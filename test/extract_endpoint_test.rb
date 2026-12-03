# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'rack'
require 'rack/mock'

require_relative '../app'

class ExtractEndpointTest < Minitest::Test
  PATH = '/api/v1/document/extract'
  PDF_PATH = File.expand_path('fixtures/two_page_template.pdf', __dir__)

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
    with_env('ANTHROPIC_API_KEY' => 'test-key', 'ANTHROPIC_BASE_URL' => 'http://127.0.0.1:9') do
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

  def test_unreachable_model_is_502
    with_env('ANTHROPIC_API_KEY' => 'test-key', 'ANTHROPIC_BASE_URL' => 'http://127.0.0.1:9') do
      response = post(PATH, 'file' => upload(PDF_PATH))

      assert_equal 502, response.status
      assert_match(/APIConnectionError/, JSON.parse(response.body)['error'])
    end
  end

  private

  def post(path, params)
    Rack::MockRequest.new(DocBox::API).post(path, params: params)
  end

  def upload(path)
    Rack::Multipart::UploadedFile.new(path, 'application/octet-stream', true)
  end

  def with_env(vars)
    saved = vars.keys.to_h { |k| [k, ENV.fetch(k, nil)] }
    vars.each { |k, v| ENV[k] = v }
    yield
  ensure
    saved.each { |k, v| ENV[k] = v }
  end
end
