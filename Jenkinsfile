// Deploys FE/BE image versions to an on-prem customer server over SSH.
// Two modes per customer:
//   manufapp (default): log in and run
//       cd <dir> && ./manufapp.sh stop && IMAGE_TAG_FE=<fe> IMAGE_TAG_BE=<be> ./manufapp.sh start
//     The box does its own ECR login with its own AWS credentials.
//   compose: Jenkins gets an ECR token with its own AWS role, runs `docker login` on the box,
//     copies deploy_compose.sh there and runs it (DB dump, pull, rolling `compose up -d`,
//     nginx restart, smoke test). No AWS credentials needed on the box, and manufapp.sh's
//     Postgres provisioning is never run.
//
// Jenkins job: foundry-custom-deploy (Pipeline script from SCM, branch dev).
// Per-customer SSH private keys are Jenkins "SSH Username with private key" credentials
// whose IDs are listed in CUSTOMERS below.

def CUSTOMERS = [
    // ATC / Alisha (atc.manuf.app, via CloudFront to :8521). SSH is on :8521 too: sslh on the
    // box shares the port with the website, and :22 is closed. Compose mode: the box's AWS key
    // belongs to the old account (deleted 2026-11-28), so it cannot log in to ECR itself, and
    // manufapp.sh start needs a sudo password and rewrites the Postgres listen_addresses.
    atc: [
        host: '14.96.50.30', port: '8521', user: 'linux', dir: '~/foundry.custom',
        credId: 'onprem-atc-ssh',
        mode: 'compose', ecrAccount: '764832317227', ecrProfile: 'qa'
    ],
    // Ambrane ("mRain"). SSH on a non-standard port. Compose mode for the same reasons as ATC.
    ambrane: [
        host: '163.128.209.38', port: '56767', user: 'root', dir: '~/foundry.custom',
        credId: 'onprem-ambrane-ssh',
        mode: 'compose', ecrAccount: '764832317227', ecrProfile: 'qa'
    ],
    salasar: [
        host: '139.5.198.14', port: '22', user: 'productionserver', dir: '~/foundry.custom',
        credId: 'onprem-salasar-ssh'
    ],
    // Ravin Cables (ravin.manuf.app). The customer firewall allowlists only the Jenkins IP
    // 34.180.44.239 (sales-api-server) for SSH. The box has no usable AWS key, and
    // `manufapp.sh start` broke Postgres there on 2026-12-03, hence compose mode.
    ravin: [
        host: '136.233.50.122', port: '22', user: 'appadmin', dir: '~/foundry.custom',
        credId: 'onprem-ravin-ssh',
        mode: 'compose', ecrAccount: '764832317227', ecrProfile: 'qa'
    ],
]

def ECR_REGION = 'ap-south-1'
def SSH_OPTS = '-o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 -o ConnectTimeout=30'

pipeline {
    agent any

    parameters {
        // The first choice is the default. It is a placeholder that fails Validate, so a run
        // can never deploy to a real customer just because CUSTOMER was left untouched.
        // (2026-12-10: a Ravin run left on the old default 'salasar' put Ravin's images on Salasar.)
        choice(name: 'CUSTOMER', choices: ['-- select customer --', 'salasar', 'ravin', 'atc', 'ambrane'], description: 'On-prem customer to deploy to')
        string(name: 'FE_VERSION', defaultValue: '', trim: true, description: 'Frontend image tag, e.g. 1.39.0')
        string(name: 'BE_VERSION', defaultValue: '', trim: true, description: 'Backend image tag, e.g. v1.39.0')
    }

    environment {
        AWS_PROFILE = 'manufapp'
    }

    options {
        buildDiscarder(logRotator(numToKeepStr: '10'))
        disableConcurrentBuilds()
        timeout(time: 50, unit: 'MINUTES')
    }

    stages {
        stage('Validate') {
            steps {
                script {
                    // Versions are interpolated into a remote shell command, so only
                    // allow plain tag characters.
                    def tag = /^[A-Za-z0-9][A-Za-z0-9._-]*$/
                    if (!(params.FE_VERSION ==~ tag)) { error "FE_VERSION '${params.FE_VERSION}' is empty or invalid" }
                    if (!(params.BE_VERSION ==~ tag)) { error "BE_VERSION '${params.BE_VERSION}' is empty or invalid" }
                    def cfg = CUSTOMERS[params.CUSTOMER]
                    if (cfg == null || cfg.host.startsWith('TODO')) {
                        error "No customer selected, or no host configured for '${params.CUSTOMER}' in Jenkinsfile"
                    }
                    // A tag built for another customer (e.g. v1.48.15-ravin) must not go to this one.
                    for (ver in [params.FE_VERSION, params.BE_VERSION]) {
                        for (other in CUSTOMERS.keySet()) {
                            if (other != params.CUSTOMER && ver.toLowerCase().endsWith('-' + other)) {
                                error "Version '${ver}' is built for '${other}', not '${params.CUSTOMER}'"
                            }
                        }
                    }
                    currentBuild.displayName = "#${env.BUILD_NUMBER} ${params.CUSTOMER} FE=${params.FE_VERSION} BE=${params.BE_VERSION}"
                }
            }
        }

        stage('Deploy') {
            steps {
                script {
                    def cfg = CUSTOMERS[params.CUSTOMER]
                    def target = "${cfg.user}@${cfg.host}"
                    sshagent(credentials: [cfg.credId]) {
                        if (cfg.mode == 'compose') {
                            def registry = "${cfg.ecrAccount}.dkr.ecr.${ECR_REGION}.amazonaws.com"
                            // The token goes over the SSH session's stdin, never on a command line.
                            sh """
                                set -e
                                aws --profile ${cfg.ecrProfile} ecr get-login-password --region ${ECR_REGION} \
                                    | ssh -p ${cfg.port} ${SSH_OPTS} ${target} \
                                        'docker login --username AWS --password-stdin ${registry}'
                                scp -P ${cfg.port} ${SSH_OPTS} deploy_compose.sh ${target}:/tmp/manufapp_deploy_compose.sh
                                ssh -n -p ${cfg.port} ${SSH_OPTS} ${target} \
                                    'bash /tmp/manufapp_deploy_compose.sh ${cfg.dir} ${params.FE_VERSION} ${params.BE_VERSION}'
                            """
                        } else {
                            // Single command argument with stdin closed (-n): feeding the script over
                            // stdin let `docker compose` in `stop` swallow the rest of it, so `start`
                            // never ran. manufapp.sh start pulls the new images (ECR login + compose pull).
                            sh """
                                ssh -n -p ${cfg.port} ${SSH_OPTS} ${target} \
                                    'set -e; cd ${cfg.dir} && ./manufapp.sh stop && IMAGE_TAG_FE=${params.FE_VERSION} IMAGE_TAG_BE=${params.BE_VERSION} ./manufapp.sh start'
                            """
                        }
                    }
                }
            }
        }

        stage('Verify') {
            steps {
                script {
                    def cfg = CUSTOMERS[params.CUSTOMER]
                    sshagent(credentials: [cfg.credId]) {
                        sh """
                            ssh -n -p ${cfg.port} ${SSH_OPTS} \
                                ${cfg.user}@${cfg.host} 'cd ${cfg.dir} && ./manufapp.sh status'
                        """
                    }
                }
            }
        }
    }

    post {
        success {
            echo "✅ ${params.CUSTOMER} deployed FE=${params.FE_VERSION} BE=${params.BE_VERSION}"
            sh """
                cat > /tmp/ses-msg.json << EOF
{"Subject":{"Data":"[Jenkins] foundry.custom ${params.CUSTOMER} deployment succeeded","Charset":"UTF-8"},"Body":{"Text":{"Data":"Build #${env.BUILD_NUMBER}: ${params.CUSTOMER} FE=${params.FE_VERSION} BE=${params.BE_VERSION} deployed.\\n\\n${env.BUILD_URL}console","Charset":"UTF-8"}}}
EOF
                aws ses send-email --region ap-south-1 \
                  --from contact@manufapp.com \
                  --to abhinavkaul95@manufapp.com \
                  --message file:///tmp/ses-msg.json
            """
        }
        failure {
            echo "❌ ${params.CUSTOMER} deployment FAILED"
            sh """
                cat > /tmp/ses-msg.json << EOF
{"Subject":{"Data":"[Jenkins] foundry.custom ${params.CUSTOMER} deployment FAILED","Charset":"UTF-8"},"Body":{"Text":{"Data":"Build #${env.BUILD_NUMBER}: ${params.CUSTOMER} FE=${params.FE_VERSION} BE=${params.BE_VERSION} failed.\\n\\nConsole: ${env.BUILD_URL}console","Charset":"UTF-8"}}}
EOF
                aws ses send-email --region ap-south-1 \
                  --from contact@manufapp.com \
                  --to abhinavkaul95@manufapp.com \
                  --message file:///tmp/ses-msg.json
            """
        }
    }
}
