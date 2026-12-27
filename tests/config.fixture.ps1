# Test configuration. The suites dot-source it after the worker libraries, the way run.ps1 loads
# config.ps1; Test-Unattended.ps1 also installs it as the config.ps1 of its temporary HOME.
$WorkerProjectKey  = 'KAN'
$RepoMap           = @{ 'repo-api' = 'not-a-clone' }
$DefaultRepoLabel  = 'repo-api'
$RequiredWorkflows = @{ 'repo-api' = 'PR Build & Unit Tests' }
$JiraTransition    = @{ Backlog = '11'; InProgress = '31'; InReview = '2'; Blocked = '41'; Done = '51' }
$WorkerIgnoredDirt = @('ignored-media.bin')
