using System.Text.Json;
using System.Threading.Tasks;

namespace Blendkit.Rhino.Infra
{
    /// <summary>
    /// POST /run_blender_script with the bundled `rhino_material` recipe
    /// (tools/rhino_material.py in bk_client) on a downloaded material
    /// .blend. The recipe unpacks textures and writes a flat JSON manifest
    /// with each Principled BSDF channel's value or texture path; the
    /// Rhino-side <see cref="MaterialJsonImporter"/> rebuilds the equivalent
    /// Rhino PBR Material with bitmap-texture children.
    /// </summary>
    public static class MaterialConvertService
    {
        public static async Task<string> StartAsync(string blendPath, int appId)
        {
            var jsonPath = blendPath + ".material.json";

            var blenderExe = BlenderService.FindBlenderExe();
            var payload = new
            {
                script_id        = "rhino_material",
                blender_exe_path = blenderExe ?? "",
                blend_path       = blendPath,
                output_path      = jsonPath,
                status_message   = "Extracting material…",
                @params = new
                {
                    output_path = jsonPath,
                },
                app_id           = appId,
                addon_version    = SearchService.AddonVersion,
                platform_version = "Rhino 8",
                software         = "Rhino",
            };
            var body = await ClientLib.PostJsonAsync("/run_blender_script", payload);
            using var doc = JsonDocument.Parse(body);
            return doc.RootElement.TryGetProperty("task_id", out var tid)
                ? tid.GetString() ?? "" : "";
        }
    }
}
