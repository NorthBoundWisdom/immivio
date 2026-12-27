@tool
extends EditorPlugin

var android_export: QuestPlayerExport


func _enter_tree() -> void:
	android_export = QuestPlayerExport.new()
	add_export_plugin(android_export)


func _exit_tree() -> void:
	remove_export_plugin(android_export)
	android_export = null


class QuestPlayerExport:
	extends EditorExportPlugin

	func _get_name() -> String:
		return "QuestPlayer"

	func _supports_platform(platform: EditorExportPlatform) -> bool:
		return platform is EditorExportPlatformAndroid

	# The Android plugin registers this path at startup. Keep it out of the desktop
	# resource scan, where the arm64 library cannot load.
	func _export_begin(
		_features: PackedStringArray, debug: bool, _path: String, _flags: int
	) -> void:
		var aar := ZIPReader.new()
		var library := "libimmivio_video_layer.so"
		if aar.open(_get_android_libraries(null, debug)[0]) != OK:
			return
		var built := aar.file_exists("jni/arm64-v8a/" + library)
		aar.close()
		if not built:
			return
		var declaration := ConfigFile.new()
		declaration.set_value("configuration", "entry_symbol", "immivio_layer_extensions_init")
		declaration.set_value("configuration", "compatibility_minimum", "4.7")
		declaration.set_value("configuration", "android_aar_plugin", true)
		declaration.set_value(
			"libraries", "android.arm64", "res://addons/quest_player/bin/" + library
		)
		add_file(
			"res://addons/quest_player/layer_extensions.gdextension",
			declaration.encode_to_text().to_utf8_buffer(),
			false
		)

	func _get_android_manifest_element_contents(
		_platform: EditorExportPlatform, _debug: bool
	) -> String:
		return manifest_entries(bool(get_option("xr_features/enable_pico_plugin")))

	static func manifest_entries(pico: bool) -> String:
		if not pico:
			return ""
		return """
    <uses-permission android:name="com.picovr.permission.HAND_TRACKING" />
"""

	func _get_android_manifest_application_element_contents(
		_platform: EditorExportPlatform, _debug: bool
	) -> String:
		return application_entries(bool(get_option("xr_features/enable_pico_plugin")))

	static func application_entries(_pico: bool) -> String:
		return """
        <activity android:name="org.vrpassthroughplayer.plugin.ExternalPlaybackActivity"
            android:exported="true" android:excludeFromRecents="true"
            android:theme="@android:style/Theme.Material.NoActionBar">
            <intent-filter>
                <action android:name="android.intent.action.VIEW" />
                <category android:name="android.intent.category.DEFAULT" />
                <data android:scheme="http" /><data android:scheme="https" />
                <data android:mimeType="video/*" />
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.VIEW" />
                <category android:name="android.intent.category.DEFAULT" />
                <data android:scheme="content" /><data android:scheme="file" />
                <data android:mimeType="video/*" /><data android:mimeType="application/octet-stream" />
            </intent-filter>
            <intent-filter>
                <action android:name="android.intent.action.SEND" />
                <category android:name="android.intent.category.DEFAULT" />
                <data android:mimeType="video/*" /><data android:mimeType="application/octet-stream" />
            </intent-filter>
        </activity>
"""

	func _get_android_libraries(_platform: EditorExportPlatform, debug: bool) -> PackedStringArray:
		return PackedStringArray(
			[
				(
					"res://addons/quest_player/bin/player-plugin-%s.aar"
					% ("debug" if debug else "release")
				)
			]
		)

	func _get_android_dependencies(
		_platform: EditorExportPlatform, _debug: bool
	) -> PackedStringArray:
		# The AAR embeds jcifs without the unused HTTP NTLM adapters. Resolve only
		# its unchanged runtime dependencies here, never the original full jcifs jar.
		var manifest := "res://addons/quest_player/bin/dependencies.json"
		if not FileAccess.file_exists(manifest):
			push_error("Configure the Android workflow before exporting")
			return PackedStringArray()
		var dependencies: Variant = JSON.parse_string(FileAccess.get_file_as_string(manifest))
		if not dependencies is Array:
			push_error("Invalid Android dependency manifest")
			return PackedStringArray()
		return PackedStringArray(dependencies)
