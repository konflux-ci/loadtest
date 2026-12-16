package journey

import "fmt"
import "strings"
import "regexp"
import "time"

import logging "github.com/konflux-ci/loadtest/pkg/logging"
import types "github.com/konflux-ci/loadtest/pkg/types"

import framework "github.com/konflux-ci/e2e-tests/pkg/framework"
import utils "github.com/konflux-ci/e2e-tests/pkg/utils"

var fileList = []string{"COMPONENT-pull-request.yaml", "COMPONENT-push.yaml"}

// Parse repo name out of repo url
func getRepoNameFromRepoUrl(repoUrl string) (string, error) {
	// Answer taken from https://stackoverflow.com/questions/7124778/how-can-i-match-anything-up-until-this-sequence-of-characters-in-a-regular-exp
	// Tested with these input data:
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample.git/, match[1]: nodejs-devfile-sample
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample.git, match[1]: nodejs-devfile-sample
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample/, match[1]: nodejs-devfile-sample
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample, match[1]: nodejs-devfile-sample
	//   repoUrl: https://gitlab.example.com/abc/nodejs-devfile-sample, match[1]: nodejs-devfile-sample
	//   repoUrl: https://gitlab.example.com/abc/def/nodejs-devfile-sample, match[1]: nodejs-devfile-sample
	regex := regexp.MustCompile(`/([^/]+?)(.git)?/?$`)
	match := regex.FindStringSubmatch(repoUrl)
	if match != nil {
		return match[1], nil
	} else {
		return "", fmt.Errorf("failed to parse repo name out of url %s", repoUrl)
	}
}

// Parse repo organization out of repo url
func getRepoOrgFromRepoUrl(repoUrl string) (string, error) {
	// Answer taken from https://stackoverflow.com/questions/7124778/how-can-i-match-anything-up-until-this-sequence-of-characters-in-a-regular-exp
	// Tested with these input data:
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample.git/, match[1]: abc
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample.git, match[1]: abc
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample/, match[1]: abc
	//   repoUrl: https://github.com/abc/nodejs-devfile-sample, match[1]: abc
	//   repoUrl: https://gitlab.example.com/abc/nodejs-devfile-sample, match[1]: abc
	//   repoUrl: https://gitlab.example.com/abc/def/nodejs-devfile-sample, match[1]: abc/def
	regex := regexp.MustCompile(`^[^/]+://[^/]+/(.*)/.+(.git)?/?$`)
	match := regex.FindStringSubmatch(repoUrl)
	if match != nil {
		return match[1], nil
	} else {
		return "", fmt.Errorf("failed to parse repo org out of url %s", repoUrl)
	}
}

// Parse repo ID (<organization>/<name>) out of repo url
func getRepoIdFromRepoUrl(repoUrl string) (string, error) {
	repoOrgName, err := getRepoOrgFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}
	repoName, err := getRepoNameFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}
	return repoOrgName + "/" + repoName, nil
}

// Get file content from repository, no matter if on GitLab or GitHub
func getRepoFileContent(f *framework.Framework, repoUrl, repoRevision, fileName string) (string, error) {
	var fileContent string

	repoName, err := getRepoNameFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}
	repoOrgName, err := getRepoOrgFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}

	if strings.Contains(repoUrl, "gitlab.") {
		fileContent, err = f.AsKubeAdmin.CommonController.Gitlab.GetFile(repoOrgName+"/"+repoName, fileName, repoRevision)
		if err != nil {
			return "", fmt.Errorf("failed to get file %s from repo %s revision %s: %v", fileName, repoOrgName+"/"+repoName, repoRevision, err)
		}
	} else {
		fileResponse, err := f.AsKubeAdmin.CommonController.Github.GetFileWithOrg(repoOrgName, repoName, fileName, repoRevision)
		if err != nil {
			return "", fmt.Errorf("failed to get file %s from repo %s revision %s: %v", fileName, repoName, repoRevision, err)
		}

		fileContent, err = fileResponse.GetContent()
		if err != nil {
			return "", err
		}
	}

	return fileContent, nil
}

// Update file content in repository, no matter if on GitLab or GitHub
func updateRepoFileContent(f *framework.Framework, repoUrl, repoRevision, fileName, fileContent string) (string, error) {
	var commitSha string

	repoName, err := getRepoNameFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}
	repoOrgName, err := getRepoOrgFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}

	if strings.Contains(repoUrl, "gitlab.") {
		commitSha, err = f.AsKubeAdmin.CommonController.Gitlab.UpdateFile(repoOrgName+"/"+repoName, fileName, fileContent, repoRevision)
		if err != nil {
			return "", fmt.Errorf("failed to update file %s in repo %s revision %s: %v", fileName, repoOrgName+"/"+repoName, repoRevision, err)
		}
	} else {
		fileResponse, err := f.AsKubeAdmin.CommonController.Github.GetFile(repoName, fileName, repoRevision)
		if err != nil {
			return "", fmt.Errorf("failed to get file %s from repo %s revision %s: %v", fileName, repoName, repoRevision, err)
		}

		repoContentResponse, err := f.AsKubeAdmin.CommonController.Github.UpdateFile(repoName, fileName, fileContent, repoRevision, *fileResponse.SHA)
		if err != nil {
			return "", fmt.Errorf("failed to update file %s in repo %s revision %s: %v", fileName, repoName, repoRevision, err)
		}

		commitSha = *repoContentResponse.SHA
	}

	return commitSha, nil
}

// Template file from source repo and dir to '.tekton/...' in component repo, expanding placeholders (even in file name), no matter if on GitLab or GitHub
// Returns SHA of the commit
func templateRepoFile(f *framework.Framework, repoUrl, repoRevision, sourceRepo, sourceRepoDir, fileName string, placeholders *map[string]string) (string, error) {
	fileContent, err := getRepoFileContent(f, sourceRepo, "main", sourceRepoDir+fileName)
	if err != nil {
		return "", err
	}

	for key, value := range *placeholders {
		fileContent = strings.ReplaceAll(fileContent, key, value)
		fileName = strings.ReplaceAll(fileName, key, value)
	}

	commitSha, err := updateRepoFileContent(f, repoUrl, repoRevision, ".tekton/"+fileName, fileContent)
	if err != nil {
		return "", err
	}

	return commitSha, nil
}

// Fork repository and return forked repo URL
func ForkRepo(f *framework.Framework, repoUrl, repoRevision, suffix, targetOrgName string) (string, error) {
	// For PaC testing, let's template repo and return forked repo name
	var sourceName string
	var sourceOrgName string
	var targetName string
	var err error

	// Parse just repo name and org out of input repo url and construct target repo name
	sourceName, err = getRepoNameFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}
	sourceOrgName, err = getRepoOrgFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}

	targetName = fmt.Sprintf("%s-%s", sourceName, suffix)

	if strings.Contains(repoUrl, "gitlab.") {
		// Cleanup if it already exists
		logging.Logger.Debug("Deleting GitLab repo if exists before forking: %s/%s", targetOrgName, targetName)
		err = f.AsKubeAdmin.CommonController.Gitlab.DeleteRepositoryIfExists(targetOrgName + "/" + targetName)
		if err != nil {
			return "", err
		}

		// Create fork and make sure it appears
		logging.Logger.Debug("Forking GitLab repo: %s/%s -> %s/%s", sourceOrgName, sourceName, targetOrgName, targetName)
		forkedRepoURL, err := f.AsKubeAdmin.CommonController.Gitlab.ForkRepository(sourceOrgName, sourceName, targetOrgName, targetName)
		if err != nil {
			return "", err
		}

		return forkedRepoURL.WebURL, nil
	} else {
		// Cleanup if it already exists
		logging.Logger.Debug("Deleting GitHub repo if exists before forking: %s/%s", targetOrgName, targetName)
		err = f.AsKubeAdmin.CommonController.Github.DeleteRepositoryIfExists(targetName)
		if err != nil {
			return "", err
		}

		// Create fork and make sure it appears
		var forkURL string
		logging.Logger.Debug("Forking GitHub repo: %s/%s -> %s/%s", sourceOrgName, sourceName, targetOrgName, targetName)
		err = utils.WaitUntilWithInterval(func() (done bool, err error) {
			forkRepo, err := f.AsKubeAdmin.CommonController.Github.ForkRepositoryWithOrgs(sourceOrgName, sourceName, targetOrgName, targetName)
			if err != nil {
				logging.Logger.Debug("Repo forking failed, trying again: %v", err)
				return false, nil
			}
			forkURL = forkRepo.GetHTMLURL()
			return true, nil
		}, time.Second*20, time.Minute*10)
		if err != nil {
			return "", err
		}

		return forkURL, nil
	}
}

// Template PaC files
func templateFiles(f *framework.Framework, repoUrl, repoRevision, sourceRepo, sourceRepoDir string, placeholders *map[string]string) (*map[string]string, error) {
	// Template files we care about
	shaMap := &map[string]string{}
	for _, file := range fileList {
		sha, err := templateRepoFile(f, repoUrl, repoRevision, sourceRepo, sourceRepoDir, file, placeholders)
		if err != nil {
			return nil, err
		}
		logging.Logger.Debug("Templated file %s with commit %s", file, sha)
		(*shaMap)[file] = sha
	}

	return shaMap, nil
}

// doHarmlessCommit creates or updates file "just-trigger-build" with current timestamp and commits it
func doHarmlessCommit(f *framework.Framework, repoUrl, repoRevision string) (string, error) {
	fileName := "just-trigger-build"
	var fileContent string
	var sha *string
	var commitSha string

	repoName, err := getRepoNameFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}
	repoOrgName, err := getRepoOrgFromRepoUrl(repoUrl)
	if err != nil {
		return "", err
	}

	if strings.Contains(repoUrl, "gitlab.") {
		repoId := repoOrgName + "/" + repoName
		// For gitlab, we can get file content. If it fails, we assume it doesn't exist.
		fileExists := true
		existingContent, err := f.AsKubeAdmin.CommonController.Gitlab.GetFile(repoId, fileName, repoRevision)
		if err != nil {
			logging.Logger.Debug("Failed to get file %s from repo %s, assuming it does not exist: %v", fileName, repoUrl, err)
			fileExists = false
			existingContent = ""
		}
		fileContent = existingContent + fmt.Sprintf("\n# %s", time.Now().String())

		if fileExists {
			// The UpdateFile API only works for existing files.
			commitSha, err = f.AsKubeAdmin.CommonController.Gitlab.UpdateFile(repoId, fileName, fileContent, repoRevision)
			if err != nil {
				return "", fmt.Errorf("failed to update file %s in repo %s revision %s: %v", fileName, repoId, repoRevision, err)
			}
		} else {
			// CreateFile does not return the commit SHA, so fetch it via file metadata.
			_, err = f.AsKubeAdmin.CommonController.Gitlab.CreateFile(repoId, fileName, fileContent, repoRevision)
			if err != nil {
				return "", fmt.Errorf("failed to create file %s in repo %s revision %s: %v", fileName, repoId, repoRevision, err)
			}
			metadata, err := f.AsKubeAdmin.CommonController.Gitlab.GetFileMetaData(repoId, fileName, repoRevision)
			if err != nil {
				return "", fmt.Errorf("failed to get commit SHA of created file %s in repo %s revision %s: %v", fileName, repoId, repoRevision, err)
			}
			commitSha = metadata.CommitID
		}
	} else {
		// For github, we need to get SHA if file exists. The github client defaults to the
		// MY_GITHUB_ORG org; a commit/PR only triggers a PaC build if it lands on the repo the
		// component actually points to, so retarget the client at the org parsed from the URL. This
		// is a no-op for loadtest forks, whose URL org already matches MY_GITHUB_ORG.
		f.AsKubeAdmin.CommonController.Github.UpdateGithubOrg(repoOrgName)

		fileResponse, err := f.AsKubeAdmin.CommonController.Github.GetFile(repoName, fileName, repoRevision)
		if err != nil {
			// Assuming error means not found.
			logging.Logger.Debug("File %s not found in repo %s, will create it.", fileName, repoUrl)
			fileContent = ""
			sha = nil
		} else {
			existingContent, err := fileResponse.GetContent()
			if err != nil {
				return "", err
			}
			fileContent = existingContent
			sha = fileResponse.SHA
		}

		fileContent += fmt.Sprintf("\n# %s", time.Now().String())

		if sha == nil {
			// We have to assume a CreateFile function exists in the framework's github controller
			repoContentResponse, err := f.AsKubeAdmin.CommonController.Github.CreateFile(repoName, fileName, fileContent, repoRevision)
			if err != nil {
				return "", fmt.Errorf("failed to create file %s in repo %s: %v", fileName, repoUrl, err)
			}
			commitSha = *repoContentResponse.SHA
		} else {
			repoContentResponse, err := f.AsKubeAdmin.CommonController.Github.UpdateFile(repoName, fileName, fileContent, repoRevision, *sha)
			if err != nil {
				return "", fmt.Errorf("failed to update file %s in repo %s: %v", fileName, repoUrl, err)
			}
			commitSha = *repoContentResponse.SHA
		}
	}
	return commitSha, nil
}

// HandleRepoForking forks the component repository for repo-templating pipeline runs.
func HandleRepoForking(ctx *types.PerUserContext) error {
	var suffix string
	if ctx.Opts.Stage {
		suffix = ctx.Opts.RunPrefix + "-" + ctx.Namespace
	} else {
		suffix = ctx.Namespace
	}
	logging.Logger.Debug("Forking repository %s with suffix %s to %s", ctx.Opts.ComponentRepoUrl, suffix, ctx.Opts.ForkTarget)

	forkUrl, err := ForkRepo(
		ctx.Framework,
		ctx.Opts.ComponentRepoUrl,
		ctx.Opts.ComponentRepoRevision,
		suffix,
		ctx.Opts.ForkTarget,
	)
	if err != nil {
		return logging.Logger.Fail(80, "Repo forking failed: %v", err)
	}

	logging.Logger.Info("Forked %s to %s", ctx.Opts.ComponentRepoUrl, forkUrl)

	ctx.ComponentRepoUrl = forkUrl

	return nil
}
