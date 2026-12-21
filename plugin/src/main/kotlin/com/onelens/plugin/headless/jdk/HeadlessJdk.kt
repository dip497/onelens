package com.onelens.plugin.headless.jdk

import com.intellij.openapi.application.ApplicationManager
import com.intellij.openapi.application.ReadAction
import com.intellij.openapi.application.WriteAction
import com.intellij.openapi.diagnostic.logger
import com.intellij.openapi.module.Module
import com.intellij.openapi.module.ModuleManager
import com.intellij.openapi.project.DumbService
import com.intellij.openapi.project.Project
import com.intellij.openapi.projectRoots.JavaSdk
import com.intellij.openapi.projectRoots.ProjectJdkTable
import com.intellij.openapi.projectRoots.Sdk
import com.intellij.openapi.roots.ModuleRootManager
import com.intellij.openapi.roots.ModuleRootModificationUtil
import com.intellij.openapi.roots.OrderRootType
import com.intellij.openapi.roots.ProjectRootManager
import com.intellij.psi.JavaPsiFacade
import com.intellij.psi.search.GlobalSearchScope
import java.io.File

/**
 * Makes sure every Java module of a headless export has a working JDK.
 *
 * The Maven import picks each module's JDK itself. When it leaves modules with
 * no JDK, or one without class files, `java.lang.String` and the rest of the
 * JDK do not resolve and every call through a JDK type silently drops out of
 * the graph (seen as ~24% fewer CALLS edges, no error anywhere).
 */
object HeadlessJdk {
    private val log = logger<HeadlessJdk>()
    private const val SDK_NAME = "onelens-export-jdk"

    fun isAvailable(): Boolean = try {
        Class.forName("com.intellij.openapi.projectRoots.JavaSdk")
        true
    } catch (_: ClassNotFoundException) {
        false
    }

    /**
     * Attach [jdkHome] to every module whose JDK is missing or empty.
     * Returns false when `java.lang.Object` still does not resolve afterwards.
     */
    fun ensureJdk(project: Project, jdkHome: String?): Boolean {
        val withoutJdk = modulesWithoutWorkingJdk(project)
        log.info("onelens-export: module JDKs ${jdkSummary(project)}; ${withoutJdk.size} without a working JDK")
        if (withoutJdk.isEmpty() && objectResolves(project)) return true

        if (jdkHome == null || !File(jdkHome, "bin/java").isFile) {
            log.error("onelens-export: modules have no working JDK and ONELENS_JDK/JAVA_HOME ('$jdkHome') is not a JDK")
            return false
        }
        ApplicationManager.getApplication().invokeAndWait {
            val sdk = registeredJdk(jdkHome)
            WriteAction.run<Throwable> { ProjectRootManager.getInstance(project).projectSdk = sdk }
            for (module in withoutJdk) ModuleRootModificationUtil.updateModel(module) { it.inheritSdk() }
        }
        DumbService.getInstance(project).waitForSmartMode()

        val stillWithout = modulesWithoutWorkingJdk(project)
        val resolves = objectResolves(project)
        log.info(
            "onelens-export: attached $jdkHome to ${withoutJdk.size} module(s); module JDKs now ${jdkSummary(project)}; " +
                "java.lang.Object resolves=$resolves"
        )
        return stillWithout.isEmpty() && resolves
    }

    private fun registeredJdk(jdkHome: String): Sdk {
        val table = ProjectJdkTable.getInstance()
        table.findJdk(SDK_NAME)?.let { existing ->
            if (existing.homePath == jdkHome && hasClasses(existing)) return existing
            WriteAction.run<Throwable> { table.removeJdk(existing) }
        }
        val sdk = JavaSdk.getInstance().createJdk(SDK_NAME, jdkHome, false)
        WriteAction.run<Throwable> { table.addJdk(sdk) }
        return sdk
    }

    private fun modulesWithoutWorkingJdk(project: Project): List<Module> = ReadAction.compute<List<Module>, Throwable> {
        ModuleManager.getInstance(project).modules.filter { module ->
            val roots = ModuleRootManager.getInstance(module)
            roots.sourceRoots.isNotEmpty() && roots.sdk.let { it == null || !hasClasses(it) }
        }
    }

    private fun hasClasses(sdk: Sdk): Boolean = sdk.rootProvider.getFiles(OrderRootType.CLASSES).isNotEmpty()

    private fun objectResolves(project: Project): Boolean = ReadAction.compute<Boolean, Throwable> {
        JavaPsiFacade.getInstance(project).findClass("java.lang.Object", GlobalSearchScope.allScope(project)) != null
    }

    private fun jdkSummary(project: Project): Map<String, Int> = ReadAction.compute<Map<String, Int>, Throwable> {
        ModuleManager.getInstance(project).modules
            .groupingBy { module ->
                val sdk = ModuleRootManager.getInstance(module).sdk
                when {
                    sdk == null -> "<none>"
                    !hasClasses(sdk) -> "${sdk.name}(no classes)"
                    else -> sdk.name
                }
            }
            .eachCount()
    }
}
