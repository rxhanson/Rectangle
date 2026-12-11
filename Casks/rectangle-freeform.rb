cask "rectangle-freeform" do
  version "2.0.5,115"
  sha256 "b4939c3991936d7803e81b9b3ce38bc30da350d08f471d338447ba0be07f8513"

  url "https://github.com/gslava/Rectangle/releases/download/v#{version.csv.first}-freeform.#{version.csv.second}/Rectangle-Freeform.dmg"
  name "Rectangle Freeform"
  desc "Window manager with four selectable Freeform presets"
  homepage "https://github.com/gslava/Rectangle"

  depends_on macos: :sonoma
  conflicts_with cask: "rectangle"

  app "Rectangle.app"
end
