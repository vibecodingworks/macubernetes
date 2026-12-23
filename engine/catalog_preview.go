package main

// These are read-only summaries, not manifests suitable for applying. Project
// by the requested route, independently of untrusted JSON fields or case.
func catalogPreview(resource string, object map[string]any) map[string]any {
	take := func(value any, names ...string) map[string]any {
		fields, _ := value.(map[string]any)
		selected := make(map[string]any)
		for _, name := range names {
			if v, ok := fields[name]; ok {
				selected[name] = v
			}
		}
		return selected
	}
	preview := take(object, "apiVersion", "kind")
	meta := take(object["metadata"], "name", "namespace", "uid", "creationTimestamp", "annotations")
	if resource == "configmaps" || resource == "persistentvolumeclaims" {
		if labels := visibleEditFields(fields(fields(object["metadata"])["labels"])); len(labels) > 0 {
			meta["labels"] = labels
		}
	}
	preview["metadata"] = meta
	copyKeys := func(names ...string) {
		for key, value := range take(object, names...) {
			preview[key] = value
		}
	}
	switch resource {
	case "configmaps":
		// scrubObject replaces every value in the text and binary maps.
		copyKeys("immutable", "data", "binaryData")
	case "persistentvolumes", "persistentvolumeclaims":
		// Volume sources and mount options may contain sensitive host paths,
		// credentials, and driver-specific parameters.
		preview["spec"] = take(object["spec"], "storageClassName", "resources", "volumeName", "volumeMode", "accessModes", "capacity", "claimRef", "persistentVolumeReclaimPolicy")
		preview["status"] = take(object["status"], "phase", "capacity", "accessModes")
	case "storageclasses":
		copyKeys("provisioner", "reclaimPolicy", "volumeBindingMode", "allowVolumeExpansion", "parameters")
	case "customresourcedefinitions":
		// Avoid schema defaults, examples and arbitrary webhook configuration.
		spec := take(object["spec"], "group", "scope", "names", "versions")
		if versions, ok := spec["versions"].([]any); ok {
			for i, version := range versions {
				versions[i] = take(version, "name", "served", "storage", "deprecated")
			}
		} else {
			delete(spec, "versions")
		}
		preview["spec"] = spec
		preview["status"] = take(object["status"], "storedVersions")
	case "roles", "clusterroles":
		copyKeys("rules", "aggregationRule")
	case "rolebindings", "clusterrolebindings":
		copyKeys("roleRef", "subjects")
	default:
		return object
	}
	return preview
}
