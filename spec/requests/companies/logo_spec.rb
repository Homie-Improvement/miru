# frozen_string_literal: true

require "rails_helper"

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

  context "more tests 10", type: :request do
    # The advisory output the issue quotes: "Name: image_processing Version: 1.12.2 GHSA-jm85-wxjw-3vv5
    # Criticality: Critical ... Solution: update to '>= 2.0.3'". Uploaded logos go through this gem.
    it "loads image_processing at or above 2.0.3, the fixed version for GHSA-jm85-wxjw-3vv5" do
      loaded_version = Gem.loaded_specs.fetch("image_processing").version

      expect(loaded_version).to be >= Gem::Version.new("2.0.3")
    end
  end

  context "more tests 11", type: :request do
    it "processes an uploaded company logo through image_processing into a 72x72 variant" do
      company = create(:company, :with_logo)

      get logo_company_path(company)
      expect(response).to have_http_status(:found)

      # Following the representation redirect makes Active Storage run the
      # controller's variant through image_processing on the uploaded file.
      get response.headers["Location"]
      expect(response).to have_http_status(:found)

      variant_record = ActiveStorage::VariantRecord.find_by!(blob_id: company.logo.blob.id)
      processed = Vips::Image.new_from_buffer(variant_record.image.download, "")

      expect([processed.width, processed.height]).to eq([72, 72])
    end
  end

  context "more tests 12", type: :request do
    it "stores one processed 72x72 logo variant when the logo representation is followed" do
      company = create(:company, :with_logo)

      get logo_company_path(company)
      expect(response).to have_http_status(:found)

      # Following the representation redirect makes Active Storage run the
      # controller's resize_to_fill variant through image_processing and store it.
      get response.headers["Location"]
      expect(response).to have_http_status(:found)

      variant_blob = company.logo.reload.variant_records.sole.image.blob
      variant_blob.analyze

      expect(variant_blob.metadata[:width]).to eq(72)
      expect(variant_blob.metadata[:height]).to eq(72)
    end
  end

  context "more tests 13", type: :request do
    it "reuses the stored logo variant when the logo is requested again" do
      company = create(:company, :with_logo)

      2.times do
        get logo_company_path(company)
        expect(response).to have_http_status(:found)
        get response.headers["Location"]
        expect(response).to have_http_status(:found)
      end

      # A repeated request must find the variant the first request stored,
      # not process and store the same 72x72 image a second time.
      expect(company.logo.reload.variant_records.count).to eq(1)
    end
  end

  context "more tests 14", type: :request do
    it "loads image_processing at or above 2.0.3 for GHSA-jm85-wxjw-3vv5" do
      # The advisory's stated solution: "update to '>= 2.0.3'".
      expect(Gem.loaded_specs.fetch("image_processing").version).to be >= Gem::Version.new("2.0.3")
    end
  end

  context "more tests 15", type: :request do
    require "vips"
    # "Adapt any image_processing or MiniMagick call sites to the 2.x API."
    # Following the representation redirect makes Active Storage run the
    # controller's variant through image_processing, so a 2.x API break fails here.
    it "processes the uploaded logo into a 72x72 variant when the representation redirect is followed" do
      company = create(:company, :with_logo)

      get logo_company_path(company)
      expect(response).to have_http_status(:found)

      get response.headers["Location"]
      expect(response).to have_http_status(:found)

      variant = company.reload.logo.variant(resize_to_fill: [72, 72])
      expect(variant.key).to be_present
      expect(ActiveStorage::Blob.service.exist?(variant.key)).to be(true)

      image = Vips::Image.new_from_buffer(variant.download, "")
      expect([image.width, image.height]).to eq([72, 72])
    end
  end

  context "more tests 16", type: :request do
    # "In Gemfile.lock (and Gemfile wherever a constraint blocks it), upgrade rack to >= 3.2.9, webauthn to ~> 3.4.5, oauth2 to >= 2.1.0 and image_processing to >= 2.0.3."
    it "loads image_processing at or above 2.0.3, the fix for GHSA-jm85-wxjw-3vv5" do
      version = Gem.loaded_specs.fetch("image_processing").version

      expect(version).to be >= Gem::Version.new("2.0.3")
    end
  end

  context "more tests 17", type: :request do
    it "processes the logo variant once when the logo is requested twice, and stores it at 72x72" do
      company = create(:company, :with_logo)

      2.times do
        get logo_company_path(company)
        expect(response).to have_http_status(:found)

        # Following the representation redirect makes Active Storage run the
        # variant through image_processing; a broken 2.x call raises here.
        get response.headers["Location"]
        expect(response).to have_http_status(:found)
      end

      # A second request must reuse the stored variant, not process a duplicate.
      expect(ActiveStorage::VariantRecord.where(blob_id: company.logo.blob.id).count).to eq(1)

      variant = company.logo.variant(resize_to_fill: [72, 72])
      expect(variant.send(:processed?)).to be(true)
      variant.image.blob.open do |file|
        image = Vips::Image.new_from_file(file.path)
        expect([image.width, image.height]).to eq([72, 72])
      end
    end
  end

  context "more tests 18", type: :request do
    it "crops an oversized non-square logo to exactly 72x72 through the representation redirect" do
      company = create(:company)
      file_name = "test-signature-oversized.png"
      company.logo.attach(
        io: File.open(Rails.root.join("spec", "support", "fixtures", file_name)),
        filename: file_name,
        content_type: "image/png"
      )

      get logo_company_path(company)
      expect(response).to have_http_status(:found)
      expect(response.headers["Location"]).to include("/rails/active_storage/representations/redirect/")

      get response.headers["Location"]
      expect(response).to have_http_status(:found)

      # resize_to_fill must crop rather than shrink to fit, so neither side may
      # come out smaller than 72 whatever the uploaded image's aspect ratio is.
      company.logo.variant(resize_to_fill: [72, 72]).image.blob.open do |file|
        image = Vips::Image.new_from_file(file.path)
        expect([image.width, image.height]).to eq([72, 72])
      end
    end
  end
end
