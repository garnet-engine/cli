require "./spec_helper"

private def windows_tree : Hash(String, String)
  {
    "VS/VC/Auxiliary/Build/Microsoft.VCToolsVersion.default.txt" => "14.44.35207\n",
    "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/cl.exe"        => "",
    "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/link.exe"      => "",
    "Kits/10/Lib/10.0.22621.0/um/x64/kernel32.lib"               => "",
    "Kits/10/Lib/10.0.26100.0/um/x64/kernel32.lib"               => "",
    "Kits/10/Lib/10.0.99999.0/ucrt/x64/ucrt.lib"                 => "",
    "glfw/lib-vc2022/glfw3dll.lib"                               => "",
    "glfw/lib-vc2022/glfw3.dll"                                  => "",
    "VulkanSDK/Lib/vulkan-1.lib"                                 => "",
    "VulkanSDK/Bin/glslangValidator.exe"                         => "",
  }
end

describe "Garnet::CLI::Doctor.windows_checks" do
  it "finds MSVC, the newest Windows SDK, GLFW and the Vulkan SDK" do
    with_tree(windows_tree) do |root|
      env = {"WindowsSdkDir" => File.join(root, "Kits", "10"), "VULKAN_SDK" => File.join(root, "VulkanSDK")}
      checks = Garnet::CLI::Doctor.windows_checks(env, File.join(root, "VS"), [File.join(root, "crystal"), File.join(root, "glfw", "lib-vc2022")])
      checks.map(&.name).should eq ["MSVC (vswhere)", "cl.exe", "link.exe", "Windows SDK", "GLFW (glfw3dll.lib)", "glfw3.dll",
                                    "SDL3 (SDL3.lib)", "Vulkan SDK", "glslangValidator"]
      checks.reject(&.ok).map(&.name).should eq ["SDL3 (SDL3.lib)"]
      checks.reject(&.ok).all?(&.required).should be_false
      checks[1].detail.should eq File.join(root, "VS", "VC", "Tools", "MSVC", "14.44.35207", "bin", "Hostx64", "x64", "cl.exe")
      checks[3].detail.should eq "10.0.26100.0 at #{File.join(root, "Kits", "10")}"
      checks[4].detail.should eq File.join(root, "glfw", "lib-vc2022", "glfw3dll.lib")
    end
  end

  it "fails the required checks without Visual Studio or GLFW" do
    with_tree({"empty/x" => ""}) do |root|
      env = {"WindowsSdkDir" => File.join(root, "Kits", "10")}
      checks = Garnet::CLI::Doctor.windows_checks(env, nil, [File.join(root, "empty")], vulkan: false)
      checks.select(&.required).reject(&.ok).map(&.name).should eq ["MSVC (vswhere)", "cl.exe", "link.exe", "Windows SDK", "GLFW (glfw3dll.lib)", "glfw3.dll"]
      checks.map(&.name).should_not contain "Vulkan SDK"
    end
  end

  it "uses the newest MSVC toolset when Visual Studio records no default" do
    with_tree({"VS/VC/Tools/MSVC/14.29.30133/bin/Hostx64/x64/cl.exe"   => "",
               "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/cl.exe"   => "",
               "VS/VC/Tools/MSVC/14.44.35207/bin/Hostx64/x64/link.exe" => ""}) do |root|
      cl, link = Garnet::CLI::Doctor.msvc_tools(File.join(root, "VS"))
      cl.should eq File.join(root, "VS", "VC", "Tools", "MSVC", "14.44.35207", "bin", "Hostx64", "x64", "cl.exe")
      link.should_not be_nil
    end
  end
end
