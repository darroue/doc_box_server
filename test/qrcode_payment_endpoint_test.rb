# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'rack'
require 'rack/mock'

require_relative '../app'

class QrcodePaymentEndpointTest < Minitest::Test
  PATH = '/api/v1/qrcode/payment'
  PARAMS = {
    'iban' => 'CZ1234567890123456789012',
    'variable_symbol' => 1234,
    'specific_symbol' => 56,
    'constant_symbol' => 308,
    'message' => 'TEST',
    'currency' => 'CZK',
    'payment_date' => 20300115
  }.freeze

  def test_decimal_amount_as_json_number
    assert_qr 'SPD*1.0*ACC:CZ1234567890123456789012*X-VS:1234*X-SS:56*X-KS:308*AM:29087.5*MSG:TEST*DT:20300115*CC:CZK',
              post_json('29087.50')
    assert_qr 'SPD*1.0*ACC:CZ1234567890123456789012*X-VS:1234*X-SS:56*X-KS:308*AM:1000.99*MSG:TEST*DT:20300115*CC:CZK',
              post_json('1000.99')
    assert_qr 'SPD*1.0*ACC:CZ1234567890123456789012*X-VS:1234*X-SS:56*X-KS:308*AM:1000.5*MSG:TEST*DT:20300115*CC:CZK',
              post_json('1000.5')
  end

  def test_decimal_amount_as_json_string
    assert_qr 'SPD*1.0*ACC:CZ1234567890123456789012*X-VS:1234*X-SS:56*X-KS:308*AM:29087.50*MSG:TEST*DT:20300115*CC:CZK',
              post_json('"29087.50"')
  end

  def test_decimal_amount_as_form_field
    assert_qr 'SPD*1.0*ACC:CZ1234567890123456789012*X-VS:1234*X-SS:56*X-KS:308*AM:1000.99*MSG:TEST*DT:20300115*CC:CZK',
              post_form('1000.99')
  end

  def test_whole_amount_is_the_same_as_number_string_and_form_field
    expected = 'SPD*1.0*ACC:CZ1234567890123456789012*X-VS:1234*X-SS:56*X-KS:308*AM:1000*MSG:TEST*DT:20300115*CC:CZK'

    assert_qr expected, post_json('1000')
    assert_qr expected, post_json('"1000"')
    assert_qr expected, post_form('1000')
  end

  def test_zero_decimals_are_removed
    expected = 'SPD*1.0*ACC:CZ1234567890123456789012*X-VS:1234*X-SS:56*X-KS:308*AM:1000*MSG:TEST*DT:20300115*CC:CZK'

    assert_qr expected, post_json('1000.0')
    assert_qr expected, post_json('"1000.00"')
  end

  def test_invalid_amounts_are_400
    ['1000.999', '-5', '"abc"', '""', '12345678'].each { |amount| assert_rejected amount }
  end

  def test_multi_line_amounts_are_400
    ['"1000\n"', '"1000\n*ACC:CZ0000000000000000000000"'].each { |amount| assert_rejected amount }
  end

  private

  def assert_qr(payment_string, response)
    assert_includes 200..299, response.status, response.body
    assert_equal 'image/png', response.content_type

    expected = RQRCode::QRCode.new(payment_string).as_png(border_modules: 4, size: 120).to_s
    assert expected.b == response.body.b, "QR does not contain #{payment_string}"
  end

  def assert_rejected(amount)
    response = post_json(amount)

    assert_equal 400, response.status, "amount #{amount}"
    assert_equal 'amount', JSON.parse(response.body)['error'][/\A\w+/]
  end

  # Takes the amount as raw JSON, so the test controls exactly what is sent.
  def post_json(amount)
    body = JSON.generate(PARAMS).sub(/\}\z/) { ",\"amount\":#{amount}}" }
    request.post(PATH, 'CONTENT_TYPE' => 'application/json', input: body)
  end

  def post_form(amount)
    request.post(PATH, params: PARAMS.merge('amount' => amount))
  end

  def request
    Rack::MockRequest.new(DocBox::API)
  end
end
