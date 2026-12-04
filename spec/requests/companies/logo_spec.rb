# frozen_string_literal: true

require "rails_helper"
# The Gemfile declares ruby-vips with require: false, so load it here to read
# the processed variant's dimensions.
require "vips"

RSpec.describe "Companies logo", type: :request do
  describe "GET /companies/:id/logo" do
    it "temporarily redirects to a square company logo representation" do
      company = create(:company, :with_logo)

      get logo_company_path(company)

      expect(response).to have_http_status(:found)
      expect(response.headers["Location"]).to include("/rails/active_storage/representations/redirect/")
      expect(response.headers["Location"]).to include("test-image.png")
    end

    it "returns not found when the company has no logo" do
      company = create(:company)

      get logo_company_path(company)

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "logo variant processing" do
    # Following the representation redirect makes Active Storage run the
    # controller's resize_to_fill variant through image_processing, so a break
    # in the image_processing API fails these examples.
    def follow_logo_representation(company)
      get logo_company_path(company)
      expect(response).to have_http_status(:found)

      get response.headers["Location"]
      expect(response).to have_http_status(:found)
    end

    def stored_variant_dimensions(company)
      company.logo.variant(resize_to_fill: [72, 72]).image.blob.open do |file|
        image = Vips::Image.new_from_file(file.path)
        [image.width, image.height]
      end
    end

    it "loads image_processing at or above 2.0.3, the fixed version for GHSA-jm85-wxjw-3vv5" do
      expect(Gem.loaded_specs.fetch("image_processing").version).to be >= Gem::Version.new("2.0.3")
    end

    it "processes an uploaded company logo into a 72x72 variant" do
      company = create(:company, :with_logo)

      follow_logo_representation(company)

      expect(stored_variant_dimensions(company.reload)).to eq([72, 72])
    end

    it "crops an oversized non-square logo to exactly 72x72" do
      company = create(:company)
      file_name = "test-signature-oversized.png"
      company.logo.attach(
        io: File.open(Rails.root.join("spec", "support", "fixtures", file_name)),
        filename: file_name,
        content_type: "image/png"
      )

      follow_logo_representation(company)

      # resize_to_fill crops rather than shrinking to fit, so neither side may
      # come out smaller than 72 whatever the uploaded image's aspect ratio.
      expect(stored_variant_dimensions(company.reload)).to eq([72, 72])
    end

    it "reuses the stored logo variant when the logo is requested again" do
      company = create(:company, :with_logo)

      follow_logo_representation(company)
      first_variant_blob_id = company.reload.logo.variant(resize_to_fill: [72, 72]).image.blob.id

      follow_logo_representation(company)

      # A unique index allows only one variant record per transformation, so
      # the record count alone cannot show reuse; the stored blob must also be
      # the same one, not a reprocessed replacement.
      expect(company.logo.reload.variant_records.count).to eq(1)
      expect(company.reload.logo.variant(resize_to_fill: [72, 72]).image.blob.id).to eq(first_variant_blob_id)
    end
  end
end
