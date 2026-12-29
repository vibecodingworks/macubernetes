package main

type Profile struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	File string `json:"file"`
	// Only managed:// profiles carry source material. Never include it in
	// replies, logs or files on disk.
	ConfigText    string `json:"configText"`
	BaseDir       string `json:"baseDir"`
	Context       string `json:"context"`
	Namespace     string `json:"namespace"` // empty=all
	SSH           bool   `json:"ssh"`
	SSHConfig     string `json:"sshConfig"`
	SSHKnownHosts string `json:"sshKnownHosts"`
	Host          string `json:"host"` // alias or hostname
	User          string `json:"user"`
	Port          string `json:"port"` // empty inherits
	Key           string `json:"key"`
	Target        string `json:"target"` // optional override host:port
	TLSName       string `json:"tlsName"`
	TrustExec     bool   `json:"trustExec"`
	ExecDigest    string `json:"execDigest"`
	Demo          bool   `json:"demo"`
}
type ClusterInfo struct {
	Name           string `json:"name"` // context name
	Server         string `json:"server"`
	User           string `json:"user"`
	Namespace      string `json:"namespace"`
	Exec           string `json:"exec"` // exec plugin command only no args
	ExecDigest     string `json:"execDigest"`
	Issue          string `json:"issue,omitempty"`
	HasProxy       bool   `json:"hasProxy,omitempty"`
	OptionsIssue   string `json:"optionsIssue,omitempty"` // for this request's selected profile only
	NeedsSelection bool   `json:"needsSelection,omitempty"`
}
type Pod struct {
	UID             string   `json:"uid"`
	Name            string   `json:"name"`
	Namespace       string   `json:"namespace"`
	Node            string   `json:"node"`
	IP              string   `json:"ip"`
	Ready           string   `json:"ready"`              // e.g. 1/1
	PodReady        *bool    `json:"podReady,omitempty"` // Ready condition, independent of container count
	Phase           string   `json:"phase"`              // existing status used by stream and menu checks
	RawPhase        string   `json:"rawPhase,omitempty"` // API phase when different from Phase
	DisplayReason   string   `json:"displayReason,omitempty"`
	Restarts        int      `json:"restarts"`
	Created         int64    `json:"created"` // unix seconds
	Containers      []string `json:"containers"`
	ContainerStates []string `json:"containerStates,omitempty"` // same order as Containers
	Images          []string `json:"images"`
	ShellContainers []string `json:"shellContainers,omitempty"`
}
type Event struct {
	CredentialScope string `json:"credentialScope,omitempty"` // opaque cache boundary, never a credential
	State           string `json:"state"`                     // connecting/ssh/tls/syncing/online/retrying/blocked
	Stage           string `json:"stage"`                     // config,ssh,tls,api,auth,rbac,watch
	Message         string `json:"message"`                   // sanitized info/error
	Retry           int    `json:"retry"`                     // seconds until retry
	Pods            []Pod  `json:"pods"`                      // nil/no change vs [] replace, never omit if []
	Server          string `json:"server"`
	Version         string `json:"version"`
}
