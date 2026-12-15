# Release Process

This documentation guides you on how to release a new version of the Codacy Chart.

From Codacy Self-hosted vNext on, only this chart, the umbrella, is published to the stable channel. The charts of the components it installs stay in the incubator channel: `codacy/requirements.yaml` pins their exact versions, and the release pipeline packages copies of them inside the umbrella's archive, so customers never fetch them separately. The component pipelines publish to incubator only, and never promote to stable.

The release process consists of the following stages:

1.  **Deciding to release a new version**

    Elect who will be the Release Manager, agree on the scope of the new version, and decide that we're ready to release a new version of the Codacy Chart.

2.  **Preparing the release for testing**

    The Release Manager creates a release candidate branch that will be used to test the new release.

3.  **Testing and stabilizing the release**

    The Release Manager involves the QA team and relevant stakeholders in testing the new release, and applies fixes for bugs that are detected.

4.  **Launching the new release**

    The Release Manager releases and announces the new version.

The next sections include detailed instructions on how to complete each step of the release process. Make sure that you complete each step before advancing to the next one.

## 1. Deciding to release a new version

After electing the Release Manager for releasing a new Codacy Chart version:

-   [ ] 1.  Inform the Product team that you're the Release Manager for a new release in the Slack channel [#team-product](https://codacy.slack.com/channels/team-product) (tag @product).

    Ask the team to validate and agree on the product changes and the status of feature flags included in the scope of the new version.

    Confirm if the release can go ahead.

-   [ ] 2.  Inform the Engineering team that you are the Release Manager for a new release in the Slack channel [#team-engineering](https://codacy.slack.com/channels/team-engineering) (tag @engineers).

    Get a status from each squad on any changes that may be on the master branch of the components and that may be deal breakers for the release.

    Confirm if the release can go ahead.

-   [ ] 3.  Decide the new version number.

    Go to the [releases page](https://github.com/codacy/chart/releases) to find the latest version, and decide on the version for the new release.

    We follow the [semver](https://semver.org/) specification so, given a version number MAJOR.MINOR.PATCH, increment the:

    -   **MAJOR version** when you make changes that are incompatible with old values.yaml files or integrations
    -   **MINOR version** when you add functionality in a backwards compatible manner
    -   **PATCH version** when you make backwards compatible bug fixes

-   [ ] 4.  Inform all stakeholders outside the engineering team that a new release proccess is being started (tag @here in the Slack channel [#sh_releases](https://codacy.slack.com/channels/sh_releases)).

## 2. Preparing the release for testing

The Release Manager must create a release candidate branch:

-   [ ] 1.  Make sure that you have the following tools installed and that you have followed the [release notes tools requirements](https://github.com/codacy/release-notes-tools#requirements):

    -   [git](https://git-scm.com/)
    -   [helm >=3.19](https://helm.sh/docs/intro/install/)
    -   make, bash and awk

-   [ ] 2.  Clone this project on its development branch: `sh-vnext` until vNext is merged into `master`, and `master` after that.

    Use the commit that's deployed and tested on the dev environment. Its `codacy/requirements.yaml` lists the exact component versions that run together there, and those are the versions the release ships.

-   [ ] 3.  Create a new branch with the pattern `release-x.x.x`, where `x.x.x` is the new version number

    For example:

    ```bash
    git checkout -b 'release-x.x.x'
    ```

-   [ ] 4.  Tag the commit with a release candidate version following the pattern `x.x.x-RC-0`

    For example:

    ```bash
    git tag 'x.x.x-RC-0'
    ```

    The next step reads this tag to set the installation version.

-   [ ] 5.  Check the component versions and the worker image

    -   Every component in `codacy/requirements.yaml` must have an exact version, never a range such as `>=1.0.0`, from the incubator repository. A release must contain only what was tested.
    -   `global.workerManager.workers.config.imageVersion` in `./codacy/values.yaml` is the tag of the analysis worker's image (codacy-worker-sh). The worker is an image, not a chart, so its tag is pinned there. Check that it's the tag running on the dev environment.
    -   The pinned codacy-tools-sh chart must record the codacy-trivy image it runs, in the annotation `codacy.com/trivy-image`. When the chart is pushed, `scripts/trivy-image-annotation.sh` copies the annotation into `./codacy/Chart.yaml`, and the push fails without it. codacy-trivy's scheduled job reads it from the stable channel and keeps that image's vulnerability databases fresh for 6 months after the release. A release without it never gets fresh databases.

    Then run the following command:

    ```bash
    rm .version; make create_version_file update_dependencies
    ```

    These Makefile targets:

    -   Create a `.version` file based on the most recent tag that you created on the previous step.
    -   Download the pinned component charts into `codacy/charts`, which fails if a pinned version doesn't exist.
    -   Check the worker image tag. To change it, add `WORKER_VERSION=sh-x.y.z` to the command.
    -   Set `global.codacy.installation.version` to this version, and `global.codacy.documentation.version` to `latest`, in `./codacy/values.yaml`.

    They change only those lines of `./codacy/values.yaml` (`scripts/set-value.sh`), so the commit's diff shows just the versions. Check that it does.

-   [ ] 6.  Commit the updated `./codacy/values.yaml` to the branch

    For example:

    ```bash
    git commit -m 'release: prepare x.x.x' codacy/values.yaml
    ```

    Don't commit `requirements.lock` or `codacy/charts`: the release pipeline downloads the pinned charts again when it packages the umbrella. Don't add `[skip ci]` to commits on the release branch, as commits on `sh-vnext` do: the release pipeline must run.

-   [ ] 7.  Move the tag to the latest commit you have just done

    For example:

    ```bash
    git tag -f 'x.x.x-RC-0'
    ```

    This version will be published to the [incubator](https://charts.codacy.com/incubator/api/charts) channel in the next steps.

-   [ ] 8.  Push the commit

    ```bash
    git push origin refs/tags/x.x.x-RC-0 && git push --set-upstream origin 'release-x.x.x'
    ```

    This triggers the release pipeline. It packages the umbrella with copies of the pinned component charts inside and pushes it to the [incubator](https://charts.codacy.com/incubator/api/charts) channel. It then deploys it to [the release environment described in this table](README.md#development-installations), and test-installs it on the supported Kubernetes versions.

-   [ ] 9.  Bring in fixes (only if the build or the tests find a problem)

    -   **Fixes on the chart**

        Merge the fix to the development branch first, through an approved pull request, then cherry-pick it:

        ```bash
        git cherry-pick <commit-hash>
        ```

        Ensure the cherry-pick commit is free from any conflicts.

    -   **Fixes on a component**

        Merge the fix to the default branch of the component's repository in the [codacy-sh](https://github.com/codacy-sh) organization. Its pipeline publishes a new version of the component's image and chart to incubator. Then raise only that component's version in `codacy/requirements.yaml` on the release branch. For a fix in the analysis worker, change the worker image tag instead, as in step 5.

        The new version also contains everything else merged into that component since the pinned version, so check those changes with the component's owners. Publishing a fix on top of an older version needs a maintenance branch in the component's repository, which doesn't exist yet (SH-61).

        Never promote the component's chart to stable. Only the umbrella is promoted, at the end of the release pipeline.

    If you brought in any fixes, make the next release candidate:

    1.  Tag the release branch with it:

        ```bash
        git tag 'x.x.x-RC-<n>'
        ```

    2.  Run the command of step 5 again, which checks the versions and sets the installation version to the new release candidate. Commit `./codacy/values.yaml` together with `./codacy/requirements.yaml`, which holds any version you raised:

        ```bash
        rm .version; make create_version_file update_dependencies
        git commit -m 'release: x.x.x-RC-<n>' codacy/values.yaml codacy/requirements.yaml
        ```

    3.  Move the tag to that commit and push both:

        ```bash
        git tag -f 'x.x.x-RC-<n>' && git push origin refs/tags/x.x.x-RC-<n> && git push --force-with-lease
        ```

## 3. Testing and stabilizing the release

The Release Manager must generate the release notes and announce to stakeholders the release candidate:

-   [ ] 1. Generate release notes

    Run the makefile target `get_release_notes` to automatically generate the release notes for the new version:

    ```bash
    make get_release_notes
    ```

    Make sure that the makefile target runs successfully and opens a pull request on the [codacy/docs repository](https://github.com/codacy/docs/pulls).

    The vNext components live in the codacy-sh organization and tag their versions `sh-x.y.z`. This target hasn't been run against them yet, so check that the release notes list their changes.

-   [ ] 2. Share the release candidate with all relevant stakeholders

    Share the release notes pull request with the following stakeholders to let them them know that the new release candidate is available on the [release environment](README.md#development-installations):

    -   QA team
    -   Engineering teams
    -   Solution Engineers
    -   Technical Writer
    -   Any other relevant stakeholders

The Release Manager is also responsible for ensuring that each stakeholder tests and approves the release candidate. The following sections provide details on the role of each stakeholder and the Release Manager in this process.

### Approval by the QA team

-   [ ] 1.  Validate that the features present in the changelog generated during the CircleCI pipeline work according to the requirements. Also test the CLI, Client Side Tools, and Coverage Reporter.

    No known blocker bugs should be released, and ideally no known bugs should be released. If a blocker bug is found during exploratory testing create a new task/test to cover that situation and give feedback with the identified bugs that are blocking the release to the other stakeholders.

-   [ ] 2.  Run the regression tests with our [automation test suite](https://bitbucket.org/qamine/qa-automation-tests/src/master/docs/getting-started.md#markdown-header-run-the-tests). If you find any critical path that might have been affected, make sure you add/edit the tests in our [automation test suite](https://bitbucket.org/qamine/qa-automation-tests/).

    Validate the results from the regression tests. In case some tests fail debug the problem.

-   [ ] 3.  Inform the Release Manager on [#sh_releases](https://codacy.slack.com/channels/sh_releases) about the progress/findings of the testing on the release.

### Approval by the Engineering teams

-   [ ] 1.  Do [exploratory tests](https://handbook.dev.codacy.org/engineering/guidelines/quality/levels.html#exploratory-testing) around the functionality the new features impacted to make sure everything is running as it should, and raise bugs or concerns if any.

    No known blocker bugs should be released, and ideally no known bugs should be released. If a blocker bug is found during exploratory testing create a new task/test to cover that situation and give feedback with the identified bugs that are blocking the release to the other stakeholders.

-   [ ] 2.  Inform the Release Manager on [#sh_releases](https://codacy.slack.com/channels/sh_releases) about the progress/findings of the testing on the release.

### Approval by the Solution Engineers

-   [ ] 1.  Perform a fresh installation of the release candidate

-   [ ] 2.  Perform an upgrade on an existing installation

-   [ ] 3.  Inform the Release Manager on [#sh_releases](https://codacy.slack.com/channels/sh_releases) about the progress/findings of the testing on the release.

### Approval by the Technical Writer

The Technical Writer reviews the generated release notes by making adjustments directly on the corresponding Jira tickets and generating the release notes again to collect the most up-to-date information, including any cherry-picks that were done in the release branch.

[Read more about the release notes process](https://codacy.slite.com/app/docs/X1IGdfa0vr1Rg4).

### Approval by the Release Manager

If there are fixes for bugs identified during the testing stage, bring them in and make the next release candidate, as in step 9 of [Preparing the release for testing](#2-preparing-the-release-for-testing), and restart the testing and stabilization stage with the new release candidate version. [Patching a release](#patching-a-release) is for fixes after a release.

When all stakeholders have approved the release candidate, give a go-ahead of the release by clicking the Manual Approval step for QA and for the Solutions Engineers in the CircleCI workflow of your release candidate branch. After this Manual Approval on CircleCI the workflow will promote the release candidate, the umbrella chart only, to the [stable](https://charts.codacy.com/stable/api/charts) channel.

The two Manual Approval steps wait only for the install jobs, not for the QA test jobs (`test_api`, `test_apiv3`, `test_web`, `test_web_permissions`, `test_e2e`, `test_quarantine` and `test_check_cookies_expired_releases_k8s`), so that a failing test can't block an approved release. Check the test jobs' results before you click.

## 4. Launching the new release

The Release Manager must ensure that we have a stable release candidate and that both the QA team and relevant stakeholders have approved the release.

Then, the Release Manager releases and announces the new version:

-   [ ] 1.  If all is good give a public OK to the release

-   [ ] 2.  Tag the CLI and Coverage Reporter with the version of the release being done.

    **Note:** This process will be improved in [REL-51](https://codacy.atlassian.net/browse/REL-51)

    1.  Go to the repository (or clone it)

    2.  Checkout the version that was validated to work with the current release:

         ```bash
         git checkout x.x.x
         ```

    3.  Tag the commit with the current release version prefixed with `self-hosted-`:

         ```bash
         git tag self-hosted-x.x.x
         ```

    4.  Push the new tag:

         ```bash
         git push --tag origin self-hosted-x.x.x
         ```

    The final version will be `x.x.x`.

-   [ ] 3.  Finally, [document the new Codacy Self-hosted version](https://github.com/codacy/docs/blob/master/CONTRIBUTING.md#documenting-a-new-codacy-self-hosted-release) in `codacy/docs`.

-   [ ] 4.  Approve the `manual_release_notes_hold` step of the release workflow once that page is published.

    The next job, `publish_release_notes`, creates the version's GitHub release with a link to `https://docs.codacy.com/release-notes/self-hosted/self-hosted-vx.x.x/`, and the job after it announces the release in [#sh_releases](https://codacy.slack.com/channels/sh_releases).

## Patching a release

A patch release, such as `20.0.1`, is the previous release with only the versions that need a fix raised:

-   [ ] 1.  Create the patch branch from the release it fixes

    ```bash
    git checkout -b 'release-20.0.1' 'release-20.0.0'
    ```

-   [ ] 2.  Bring in only the fixes

    Raise the version of each component that has the fix, or the worker image tag, and cherry-pick chart fixes, as described in step 9 of [Preparing the release for testing](#2-preparing-the-release-for-testing). Leave every other version as the previous release had it.

-   [ ] 3.  Follow up with a normal release

    Continue directly from step 4 of [Preparing the release for testing](#2-preparing-the-release-for-testing).
