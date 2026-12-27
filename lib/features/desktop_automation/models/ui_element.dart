/// Defines how an element is located and acted upon on the screen.
class UIElement {
  final String id; // Unique ID (e.g. "node_12")
  final String? stableId; // Stable UIA-derived ID across observations
  final String name; // Text or label
  final String role; // Button, TextBox, etc.
  final String type; // The specific UIA ControlType
  final String? automationId;
  final String? className;
  final String? frameworkId;
  final int? processId;
  final String? hierarchyPath;
  final String? windowTitle;
  final String? windowClassName;
  final int? windowHandle;
  final bool isSystemSurface;
  final Map<String, dynamic> boundingBox; // {x, y, width, height}
  final bool isClickable;
  final bool isKeyboardFocusable;
  final bool isEnabled;
  final bool isFocused;
  final bool? isEditable;
  final bool isOffscreen;
  final String? value;
  final String? selection;

  const UIElement({
    required this.id,
    this.stableId,
    required this.name,
    required this.role,
    required this.type,
    this.automationId,
    this.className,
    this.frameworkId,
    this.processId,
    this.hierarchyPath,
    this.windowTitle,
    this.windowClassName,
    this.windowHandle,
    this.isSystemSurface = false,
    required this.boundingBox,
    this.isClickable = false,
    this.isKeyboardFocusable = false,
    this.isEnabled = true,
    this.isFocused = false,
    this.isEditable,
    this.isOffscreen = false,
    this.value,
    this.selection,
  });

  factory UIElement.fromJson(Map<String, dynamic> json) {
    return UIElement(
      id: json['id'] as String,
      stableId: json['stableId'] as String?,
      name: json['name'] as String? ?? '',
      role: json['role'] as String? ?? 'unknown',
      type: json['type'] as String? ?? '',
      automationId: json['automationId'] as String?,
      className: json['className'] as String?,
      frameworkId: json['frameworkId'] as String?,
      processId: json['processId'] as int?,
      hierarchyPath: json['hierarchyPath'] as String?,
      windowTitle: json['windowTitle'] as String?,
      windowClassName: json['windowClassName'] as String?,
      windowHandle: json['windowHandle'] as int?,
      isSystemSurface: json['isSystemSurface'] as bool? ?? false,
      boundingBox: json['boundingBox'] as Map<String, dynamic>? ?? {},
      isClickable: json['isClickable'] as bool? ?? false,
      isKeyboardFocusable: json['isKeyboardFocusable'] as bool? ?? false,
      isEnabled: json['isEnabled'] as bool? ?? true,
      isFocused: json['isFocused'] as bool? ?? false,
      isEditable: json['isEditable'] as bool?,
      isOffscreen: json['isOffscreen'] as bool? ?? false,
      value: json['value'] as String?,
      selection: json['selection'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'stableId': stableId,
    'name': name,
    'role': role,
    'type': type,
    'automationId': automationId,
    'className': className,
    'frameworkId': frameworkId,
    'processId': processId,
    'hierarchyPath': hierarchyPath,
    'windowTitle': windowTitle,
    'windowClassName': windowClassName,
    'windowHandle': windowHandle,
    'isSystemSurface': isSystemSurface,
    'boundingBox': boundingBox,
    'isClickable': isClickable,
    'isKeyboardFocusable': isKeyboardFocusable,
    'isEnabled': isEnabled,
    'isFocused': isFocused,
    if (isEditable != null) 'isEditable': isEditable,
    'isOffscreen': isOffscreen,
    'value': value,
    if (selection != null) 'selection': selection,
  };

  /// The model sees the current scan's index. Stable identities, complete
  /// geometry and hierarchy stay in memory for dispatch and flow recording.
  Map<String, dynamic> toPromptJson() {
    final map = <String, dynamic>{
      'index': int.parse(id.replaceAll(RegExp(r'[^0-9]'), '')),
      'role': role,
      if (name.isNotEmpty) 'name': name,
      if (automationId != null &&
          automationId!.isNotEmpty &&
          automationId != name)
        'automationId': automationId,
      if (name.isEmpty || role == 'pane' || role == 'custom')
        'bounds': boundingBox,
      if (isEditable == true) 'editable': true,
      if (!isEnabled) 'enabled': false,
      if (isOffscreen) 'offscreen': true,
      if (isFocused) 'focused': true,
      if (selection != null) 'selection': selection,
    };
    if (isFocused && (selection != null || isEditable == true)) {
      map['editorText'] = value;
    } else if (value != null && value!.isNotEmpty && value != name) {
      map['value'] = value;
    }
    return map;
  }
}
