# realmjoin-package-jumpstarter

## Usage
JumpstartRealmJoinPackage.ps1 [-RepositoryPath \<string\>] [-RepositoryName \<string\>] [-RepositoryNamespace \<string\>] [-GitlabPersonalAccessToken \<string\>] [-ForceBrowserLogin] [-DoNotUseBrowserLogin] [-GitUseSsh] [-DoNotQueryParameters] [-DoNotCreateRepository] [-DoNotCloneRepository] [-DoNotCopyTemplate] [-DoNotRunTemplateScript] [\<CommonParameters\>]

## GitLab Authentication
A personal access token is used if one is available (parameter `-GitlabPersonalAccessToken`, env var `GitLabToken` or a `gl.token` file in the current or parent directory). Otherwise the script opens the default browser to sign in to GitLab.

* `-ForceBrowserLogin`: sign in using the browser even if a personal access token is available.
* `-DoNotUseBrowserLogin`: never open the browser, ask for a personal access token instead.

## Run Directly from GitHub (without parameters)
```
@"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command "iex ((New-Object System.Net.WebClient).DownloadString('https://raw.githubusercontent.com/realmjoin/realmjoin-package-jumpstarter/master/JumpstartRealmJoinPackage.ps1'))"
```

## Run Directly from GitHub With Parameters
```
@"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -Command "iex ('& {' + ((New-Object System.Net.WebClient).DownloadString('https://raw.githubusercontent.com/realmjoin/realmjoin-package-jumpstarter/master/JumpstartRealmJoinPackage.ps1')) + '} -RepositoryPath new_project -RepositoryName ''New Project Test'' -GitlabPersonalAccessToken REPLACE_ME -DoNotQueryParameters')"
```
