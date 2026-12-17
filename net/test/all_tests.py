#!/usr/bin/python3
#
# Copyright 2018 The Android Open Source Project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

import argparse
import importlib
import sys
import unittest

import gki
import namespace
import net_test

all_test_modules = [
    'anycast_test',
    'bpf_test',
    'csocket_test',
    'cstruct_test',
    'kernel_feature_test',
    'leak_test',
    'multinetwork_test',
    'neighbour_test',
    'netlink_test',
    'nf_test',
    'parameterization_test',
    'ping6_test',
    'resilient_rs_test',
    'sock_diag_test',
    'srcaddr_selection_test',
    'sysctls_test',
    'tcp_fastopen_test',
    'tcp_nuke_addr_test',
    'tcp_repair_test',
    'xfrm_algorithm_test',
    'xfrm_test',
    'xfrm_tunnel_test',
]


def FilterTests(suite, exclude_test_ids):
  """Returns a new TestSuite, skipping tests that exactly match the exclude_test_ids.

  Args:
    suite: The unittest.TestSuite to filter.
    exclude_test_ids: A list of exact test IDs to exclude.

  Returns:
    A new unittest.TestSuite containing only the non-excluded tests.
  """
  new_suite = unittest.TestSuite()
  for test in suite:
    if isinstance(test, unittest.TestSuite):
      # Recursively filter nested suites
      sub_suite = FilterTests(test, exclude_test_ids)
      if sub_suite.countTestCases() > 0:
        new_suite.addTest(sub_suite)
    elif isinstance(test, unittest.TestCase):
      # Check for exact match
      if test.id() in exclude_test_ids:
        continue
      new_suite.addTest(test)
  return new_suite


def RunTests(modules_to_test, excludes=None, test_name_patterns=None):
  print('Running on %s %s %s %s/%s-%sbit%s%s'
        % (net_test.SYSNAME, net_test.RELEASE, net_test.LINUX_VERSION,
           net_test.TRUE_ARCH, net_test.ARCH, net_test.BITNESS,
           ' GKI' if gki.IS_GKI else '', ' GSI' if net_test.IS_GSI else ''),
        file=sys.stderr)
  namespace.EnterNewNetworkNamespace()

  # First, run InjectTests on all modules, to ensure that any parameterized
  # tests in those modules are injected.
  for name in modules_to_test:
    importlib.import_module(name)
    if hasattr(sys.modules[name], 'InjectTests'):
      sys.modules[name].InjectTests()

  test_loader = unittest.TestLoader()
  if test_name_patterns:
    # PythonTestBase passes the full Tradefed 'Class#method' filter when the
    # method name contains non-word chars (e.g. '-' or ',' in xfrm tests, or
    # '*' wildcards), while unittest.TestLoader matches 'module.Class.method'.
    # Prefix module-less 'Class#method*' wildcards with '*.' so they match the
    # module-qualified test name without altering plain '-k' globs.
    module_prefixes = tuple(f'{m}.' for m in modules_to_test)
    patterns = []
    for raw_pattern in test_name_patterns:
      pattern = raw_pattern.replace('#', '.')
      if '*' not in pattern:
        pattern = f'*{pattern}*'
      elif (
          '#' in raw_pattern
          and not pattern.startswith('*')
          and not pattern.startswith(module_prefixes)
      ):
        pattern = f'*.{pattern}'
      patterns.append(pattern)
    test_loader.testNamePatterns = patterns
  test_suite = test_loader.loadTestsFromNames(modules_to_test)

  # Filter the tests if exclude patterns are provided
  if excludes:
    test_suite = FilterTests(test_suite, excludes)

  if not test_name_patterns:
    assert test_suite.countTestCases() > 0, (
        'Inconceivable: no tests found or all tests are filtered out! Command'
        ' line: %s'
        % ' '.join(sys.argv)
    )

  runner = unittest.TextTestRunner(verbosity=2)
  result = runner.run(test_suite)
  sys.exit(not result.wasSuccessful())


def Main():
  # Use argparse to handle filter options and positional module arguments.
  parser = argparse.ArgumentParser(
      description='Run network tests.',
      formatter_class=argparse.ArgumentDefaultsHelpFormatter,
  )

  parser.add_argument(
      '--exclude',
      action='append',
      dest='excludes',
      help=(
          'Do not run tests with the exact specified ID. Can be used multiple'
          ' times.'
      ),
  )

  parser.add_argument(
      '-k',
      action='append',
      dest='test_name_patterns',
      help=(
          'Only run test methods and classes matching the pattern or substring.'
          ' Can be used multiple times.'
      ),
  )

  parser.add_argument(
      'modules',
      nargs='*',
      help=(
          'Specific test modules to run. If not specified, all modules will'
          ' be run'
      ),
  )

  args = parser.parse_args()

  # Determine which modules to run
  modules_to_run = args.modules or all_test_modules

  RunTests(
      modules_to_run,
      excludes=args.excludes,
      test_name_patterns=args.test_name_patterns,
  )


if __name__ == '__main__':
  Main()
